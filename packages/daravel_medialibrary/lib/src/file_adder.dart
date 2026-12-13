// Follows spatie/laravel-medialibrary and spatie/image, Copyright (c)
// Spatie bvba, MIT License: see THIRD_PARTY_NOTICES.md.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'collection.dart';
import 'interacts_with_media.dart';
import 'loaded_media.dart';
import 'media.dart';
import 'media_library.dart';
import 'presigned_upload.dart';

/// Thrown when a file cannot be added: too big, a disallowed file name, or
/// refused by its collection.
final class FileCannotBeAdded extends DaravelException {
  /// A file that cannot be added: [message].
  FileCannotBeAdded(super.message);
}

/// Thrown when a file's type, read from its content, is not one of the
/// types allowed (Spatie's `MimeTypeNotAllowed`).
final class MimeTypeNotAllowed extends FileCannotBeAdded {
  /// A file of [mimeType] where only [allowedMimeTypes] are allowed.
  MimeTypeNotAllowed(this.mimeType, this.allowedMimeTypes)
    : super(
        'File has a mime type of $mimeType, while only '
        '${allowedMimeTypes.join(', ')} are allowed',
      );

  /// The type read from the file's content.
  final String mimeType;

  /// The types that were allowed.
  final List<String> allowedMimeTypes;
}

/// Thrown by `addMediaFromPresignedUpload` for a token this application
/// did not make with [MediaLibrary.presignUpload] (changed, cut, or made
/// with a key it no longer knows), or one past its expiry.
final class InvalidUploadToken extends FileCannotBeAdded {
  /// A token that cannot be used: [message].
  InvalidUploadToken(super.message);

  /// A token that does not decrypt, or not to a presigned upload.
  InvalidUploadToken.invalid() : this('The upload token is not valid.');

  /// A token past its expiry.
  InvalidUploadToken.expired() : this('The upload token has expired.');
}

/// Thrown by `addMediaFromUrl` when the file cannot be downloaded
/// (Spatie's `UnreachableUrl`).
///
/// [message] is Spatie's, with the URL as it was given but without a user
/// name, password, query or fragment, which may hold secrets. [reason]
/// says why, for the application's logs; neither names an address the
/// host resolved to.
final class UnreachableUrl extends FileCannotBeAdded {
  /// [url] could not be downloaded, for [reason].
  UnreachableUrl(String url, this.reason)
    : super('Url `${shownUrl(url)}` cannot be reached');

  /// Why the URL could not be downloaded: `the host was not found`, `the
  /// host has an address that is not public`, `the server answered with
  /// status 404`, `it took longer than 30 s`, ...
  final String reason;
}

/// Thrown by `addMediaFromUrl` for a URL it does not download at all
/// (Spatie's `InvalidUrl`): not `http://` or `https://`, `http://` when
/// it is not allowed, with a user name or password, without a host, or
/// with a numeric host that is not an IP address written out.
///
/// The URL is repeated without a user name, password, query or fragment.
final class InvalidUrl extends DaravelException {
  /// [url] is not downloaded: [because].
  InvalidUrl(String url, String because)
    : super('Could not add `${shownUrl(url)}` because $because');

  /// Spatie's message: [url] does not start with `http://` or `https://`.
  InvalidUrl.doesNotStartWithProtocol(String url)
    : this(url, 'it does not start with either `http://` or `https://`');
}

/// [url] without a user name, password, query or fragment, to repeat in a
/// message: its scheme, host, port and path as `Uri` reads them. When
/// `Uri` cannot read it, or reads no host in it, nothing after its scheme
/// is shown (`https://…`, `https:…`), as a user name or password may be
/// where it fails. Not exported.
String shownUrl(String url) {
  final text = url.trim();
  final uri = Uri.tryParse(text);
  if (uri == null) {
    final scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:(//)?')
        .matchAsPrefix(text);
    return '${scheme?[0] ?? ''}…';
  }
  if (!uri.hasAuthority) {
    // `https:user:pw@h/` reads as a path: show the scheme only, and a path
    // without a scheme only when it holds no `@`.
    if (uri.hasScheme) {
      return '${uri.scheme}:…';
    }
    return uri.path.contains('@') ? '…' : uri.path;
  }
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return '${uri.hasScheme ? '${uri.scheme}:' : ''}'
      '${uri.hasAuthority ? '//$host${uri.hasPort ? ':${uri.port}' : ''}' : ''}'
      '${uri.path}';
}

/// Refuses [mimeType] with [MimeTypeNotAllowed] when [allowed] is not empty
/// and holds neither it nor its `type/*`, as Laravel's `mimetypes` rule
/// Spatie checks with. Not exported.
void guardMimeType(String mimeType, List<String> allowed) {
  if (allowed.isEmpty ||
      allowed.contains(mimeType) ||
      allowed.contains('${mimeType.split('/').first}/*')) {
    return;
  }
  throw MimeTypeNotAllowed(mimeType, allowed);
}

/// Spatie's `FileIsTooBig` message, for a file of [size] bytes over [max].
/// Not exported.
FileCannotBeAdded fileTooBig(int size, int max) => FileCannotBeAdded(
  'File has a size of ${humanReadableFileSize(size)} which is greater than '
  'the maximum allowed ${humanReadableFileSize(max)}',
);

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
       _sourcePath = null,
       _release = null,
       _claim = null;

  FileAdder._source(
    this._subject, {
    required String fileName,
    required this._size,
    required this._mimeType,
    required Stream<List<int>> Function() this._open,
    this._sourceDisk,
    this._sourcePath,
    this._release,
  }) : _fileName = fileName,
       _mediaName = _withoutExtension(fileName),
       _read = null,
       _claim = null;

  FileAdder._claim(this._subject, UploadClaim this._claim)
    : _fileName = _claim.fileName,
      _mediaName = _withoutExtension(_claim.fileName),
      _size = null,
      _mimeType = null,
      _read = null,
      _open = null,
      _sourceDisk = null,
      _sourcePath = null,
      _release = null;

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

  /// Frees the source once [toMediaCollection] is done with it, stored or
  /// not (a download's connection).
  final Future<void> Function()? _release;

  /// The upload of a presigned form, when the file is one.
  final UploadClaim? _claim;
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
    try {
      return await _store(collection, disk);
    } finally {
      await _release?.call();
    }
  }

  Future<Media> _store(String collection, String? disk) async {
    if (!_subject.exists) {
      throw StateError(
        'Save the ${_subject.runtimeType} before adding media to it.',
      );
    }
    if (_claim case final claim?) {
      return _storeClaim(claim, collection, disk);
    }
    final config = MediaLibrary.config;
    final knownSize = _size;
    if (knownSize != null && knownSize > config.maxFileSize) {
      throw fileTooBig(knownSize, config.maxFileSize);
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
    Sniffed? sniffed;
    if (mimeType == null) {
      if (copyOnDisk) {
        mimeType = detectMimeType(await _header(_open!()));
      } else {
        sniffed = await Sniffed.read(_open!());
        mimeType = detectMimeType(sniffed.header);
      }
    }
    final Media media;
    try {
      if (knownSize != null) {
        _guardAccepted(mediaCollection, fileName, knownSize, mimeType);
      }
      media = _newMedia(
        mediaCollection,
        fileName: fileName,
        mimeType: mimeType,
        diskName: diskName,
        size: knownSize ?? 0,
      );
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
    return _stored(media, mediaCollection);
  }

  /// The row of a new media in [collection], not saved yet.
  Media _newMedia(
    MediaCollection collection, {
    required String fileName,
    required String mimeType,
    required String diskName,
    required int size,
    String? uuid,
  }) {
    final media = Media()
      ..setAttr('model_type', Relation.morphClassOf(_subject.modelDefinition))
      ..setAttr('model_id', _subject.key)
      ..setAttr('collection_name', collection.name)
      ..setAttr('name', _mediaName)
      ..setAttr('file_name', fileName)
      ..setAttr('mime_type', mimeType)
      ..setAttr('disk', diskName)
      ..setAttr('conversions_disk', collection.conversionsDiskName ?? diskName)
      ..setAttr('size', size)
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
    if (uuid != null) {
      media.setAttr('uuid', uuid);
    }
    return media;
  }

  /// What follows a stored file: the collection's size limit, the
  /// conversions, and the row as they left it.
  Future<Media> _stored(Media media, MediaCollection collection) async {
    rememberLoadedMedia(_subject, media);
    await _applyCollectionSizeLimit(collection);
    await MediaLibrary.performConversions(media, owner: _subject);
    // A queued conversion on the sync queue updated another instance of
    // the row.
    final stored = await Media.query().whereKey(media.id).first() ?? media;
    rememberLoadedMedia(_subject, stored);
    return stored;
  }

  /// Adds the file of a presigned upload: on its own disk only, once while
  /// its media exists (the media takes the upload's UUID, which the
  /// `media` table keeps unique, so the losers of a race are refused),
  /// within the size it was made for and `MEDIA_MAX_FILE_SIZE`, and of a
  /// type the collection accepts, read from the content. The staged file
  /// is checked, copied to the media's path, and the copy checked again:
  /// the form works until it expires, so the staged file can be replaced
  /// in between. Then the staged file is deleted. A refusal leaves no row
  /// and no media file, and the staged file where it was.
  Future<Media> _storeClaim(
    UploadClaim claim,
    String collection,
    String? disk,
  ) async {
    final config = MediaLibrary.config;
    final fileName = sanitizeFileName(
      _fileName,
      disallowed: config.disallowedExtensions,
    );
    final mediaCollection = _subject.mediaCollection(collection);
    final diskName = disk ?? mediaCollection.diskName ?? claim.disk;
    final target = Storage.disk(diskName);
    if (Storage.disk(claim.disk).name != target.name) {
      throw FileCannotBeAdded(
        'The file was uploaded to disk `${claim.disk}`, not to disk '
        '`$diskName` of the collection named `$collection`',
      );
    }
    if (await Media.query().where('uuid', claim.uuid).first() != null) {
      throw FileCannotBeAdded('The upload was already added.');
    }
    final limit = math.min(claim.size, config.maxFileSize);
    final int staged;
    try {
      staged = await target.size(claim.path);
    } on StorageException {
      throw FileCannotBeAdded(
        'The uploaded file was not found: it was not sent, or it was '
        'removed.',
      );
    }
    if (staged > limit) {
      throw fileTooBig(staged, limit);
    }
    final mimeType = detectMimeType(
      await _header(target.readStream(claim.path)),
    );
    _guardAccepted(mediaCollection, fileName, staged, mimeType);
    final media = _newMedia(
      mediaCollection,
      fileName: fileName,
      mimeType: mimeType,
      diskName: diskName,
      size: staged,
      uuid: claim.uuid,
    );
    try {
      // The row comes before the copy, and its UUID is unique: of claims
      // racing past the check above, only one gets a row, and only it
      // writes to its own media path.
      await media.save();
    } on UniqueConstraintViolationException {
      throw FileCannotBeAdded('The upload was already added.');
    }
    try {
      await target.copy(claim.path, media.path());
      final size = await target.size(media.path());
      if (size > limit) {
        throw fileTooBig(size, limit);
      }
      final copiedType = detectMimeType(
        await _header(target.readStream(media.path())),
      );
      _guardAccepted(mediaCollection, fileName, size, copiedType);
      if (size != staged || copiedType != mimeType) {
        media
          ..setAttr('size', size)
          ..setAttr('mime_type', copiedType);
        await media.save();
      }
    } on Object {
      try {
        await target.deleteDirectory(media.directory);
      } on Object {
        // The error that stopped the copy is the one thrown.
      }
      await Media.query().whereKey(media.id).builder.delete();
      rethrow;
    }
    try {
      await target.delete(claim.path);
    } on Object {
      // Added: the row's UUID refuses the token from now on, and the
      // lifecycle rule removes the staged file.
    }
    return _stored(media, mediaCollection);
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
/// [disallowed] extension in any segment (`shell.php.jpg` included), and
/// one that is empty, `.` or `..` once cleaned.
String sanitizeFileName(String fileName, {List<String> disallowed = const []}) {
  final sanitized = fileName
      .replaceAll(RegExp(r'\p{C}+', unicode: true), '')
      .replaceAll(RegExp(r'\p{Z}', unicode: true), '-')
      .replaceAll(RegExp(r'[#/\\]'), '-');
  if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
    // It would name the media's directory, or the one above it.
    throw FileCannotBeAdded(
      'The file name `$fileName` (sanitized to `$sanitized`) is not a file '
      'name.',
    );
  }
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
/// there. [release] runs when `toMediaCollection` is done, whether or not
/// it stored the file. Not exported: `InteractsWithMedia` makes these.
FileAdder streamingFileAdder(
  InteractsWithMedia subject, {
  required String fileName,
  required Stream<List<int>> Function() open,
  int? size,
  String? mimeType,
  String? sourceDisk,
  String? sourcePath,
  Future<void> Function()? release,
}) => FileAdder._source(
  subject,
  fileName: fileName,
  size: size,
  mimeType: mimeType,
  open: open,
  sourceDisk: sourceDisk,
  sourcePath: sourcePath,
  release: release,
);

/// A [FileAdder] of the presigned upload [claim]. Not exported:
/// `InteractsWithMedia.addMediaFromPresignedUpload` makes these.
FileAdder claimingFileAdder(InteractsWithMedia subject, UploadClaim claim) =>
    FileAdder._claim(subject, claim);

/// A stream whose first [UploadedFile.headerLength] bytes were read to
/// detect its type; [stream] replays them, then reads on. Not exported.
final class Sniffed {
  Sniffed._(this.header, this._chunks, this._rest);

  /// The first bytes, at most [UploadedFile.headerLength].
  final Uint8List header;
  final List<List<int>> _chunks;
  final StreamIterator<List<int>> _rest;
  bool _listened = false;

  /// Reads the first bytes of [source]; the rest waits for [stream].
  static Future<Sniffed> read(Stream<List<int>> source) async {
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
    return Sniffed._(header.takeBytes(), chunks, rest);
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
