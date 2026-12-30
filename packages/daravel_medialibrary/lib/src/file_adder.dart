// Follows spatie/laravel-medialibrary and spatie/image, Copyright (c)
// Spatie bvba, MIT License: see THIRD_PARTY_NOTICES.md.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'collection.dart';
import 'conversion_gate.dart' show ConversionQueueFullException;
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
/// message: its scheme, host, port and path as `Uri` reads them, with a
/// password-shaped `user:pw@` in the path masked ([redactUrl]). When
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
  // The path through the shared redactor: a password-shaped `user:pw@`
  // in it (`/app:pw@files/`, a nested URL) is masked like the URL's own.
  return '${uri.hasScheme ? '${uri.scheme}:' : ''}'
      '${uri.hasAuthority ? '//$host${uri.hasPort ? ':${uri.port}' : ''}' : ''}'
      '${redactUrl(uri.path)}';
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

/// Refuses [fileName] with [FileCannotBeAdded] when it and [mimeType], read
/// from the content whose first bytes are [header], disagree: what serves a
/// file by its name (a web server on `public/storage`, `Storage.response`)
/// and what serves it by its stored type (S3) must send the same type, and
/// one a browser runs only for content that is of it.
///
/// - Every extension of the name counts, not only the last: Apache types a
///   file by each of them (`y.html.fr` is a page), and the media library
///   does not know which one a server picks. Each one that is a page's or
///   an XML document's (SVG included) needs content of that kind; one that
///   is a script's needs text, which JavaScript is to the content check (a
///   browser runs no script it is sent to, only one a page includes).
/// - A page or XML document needs a name with an extension of its kind.
/// - Content that starts as a browser's sniffer takes for a page or XML
///   (`<p`, `<script`, `<!--`, ...) needs a name of a known type, whatever
///   type the content check read (markup followed by a NUL is binary to
///   it): without one, a server may send no type and the browser sniffs
///   it.
///
/// `MEDIA_CHECK_NAME_MATCHES_CONTENT` turns this off. Not exported.
void guardNameMatchesContent(
  String fileName,
  String mimeType, [
  List<int> header = const [],
]) {
  final nameKinds = {
    for (final segment in fileName.toLowerCase().split('.').skip(1))
      ?_activeKind(_extensionType(segment)),
  };
  final contentKind = _activeKind(mimeType);
  final bool matches;
  if (contentKind != null) {
    matches =
        nameKinds.isNotEmpty && nameKinds.every((kind) => kind == contentKind);
  } else {
    matches =
        nameKinds.every((kind) => kind == 'script' && _isText(mimeType)) &&
        !(nameKinds.isEmpty &&
            mimeTypeOf(fileName) == 'application/octet-stream' &&
            _looksLikeMarkup(header));
  }
  if (!matches) {
    throw FileCannotBeAdded(
      'The file name `$fileName` is served as ${mimeTypeOf(fileName)}, but '
      'its content is $mimeType: a page, an XML document or a script is only '
      'added under a name of its own type.',
    );
  }
}

/// The type a server gives the extension [segment]: [mimeTypeOf]'s, and
/// for the page, XML and script extensions of Debian's `mime.types` that
/// `package:mime` lacks, theirs.
String _extensionType(String segment) =>
    _debianTypes[segment] ?? mimeTypeOf('x.$segment');

final _debianTypes = <String, String>{
  'shtml': 'text/html',
  'es': 'text/javascript',
  'xhtm': 'application/xhtml+xml',
  for (final xml in [
    'atomdeleted', 'dwd', 'held', 'rsat', 'apxml', 'xcs', 'ccmp', //
    'cellml', 'cml', 'clue', 'cpl', 'mpd', 'xmls', 'emotionml', 'fdt', //
    'its', 'kbl', 'lgr', 'lostsyncxml', 'mml', 'maei', 'musd', 'relo', //
    'xsf', 'provx', 'rfcxml', 'rapd', 'sls', 'rusd', 'senmlx', 'sensmlx', //
    'cl', 'sml', 'swidtag', 'odd', 'ttml', 'gsheet', 'rsheet', 'td', //
    'uis', 'vec', 'wif', 'xav', 'xca', 'xel', 'xns', '1km', 'bmml', 'csl', //
    'dcmp', 'bdo', 'obgx', 'osm', 'systemverify', 'fo', 'wadl', 'scl', //
    'ddf', 'uo', 'xsd',
  ])
    xml: 'application/xml',
};

/// `html`, `xml` (`text/xml`, `application/xml`, any `+xml`: SVG, XHTML),
/// `script`, or `null` for a type a browser does not run.
String? _activeKind(String mimeType) {
  final type = mimeType.split(';').first.trim().toLowerCase();
  if (type == 'text/html') {
    return 'html';
  }
  if (type == 'text/xml' ||
      type == 'application/xml' ||
      type.endsWith('+xml')) {
    return 'xml';
  }
  if (type.contains('javascript') || type.contains('ecmascript')) {
    return 'script';
  }
  return null;
}

/// Whether the content check read [mimeType] as text it cannot tell
/// JavaScript from: plain text, CSV (`foo(a, b, c);` on three lines is CSV
/// to it), JSON, or nothing.
bool _isText(String mimeType) => const {
  'text/plain',
  'text/csv',
  'application/json',
  'application/x-empty',
}.contains(mimeType);

/// Whether [header], after a byte order mark and white space, starts as
/// WHATWG's MIME sniffing takes for HTML (`<!DOCTYPE HTML`, `<p`,
/// `<script`, `<!--`, ... followed by a space or `>`), or as XML (`<?xml`,
/// `<svg`), in any case.
bool _looksLikeMarkup(List<int> header) {
  var start = 0;
  if (header.length >= 3 &&
      header[0] == 0xEF &&
      header[1] == 0xBB &&
      header[2] == 0xBF) {
    start = 3;
  }
  while (start < header.length &&
      const {0x09, 0x0A, 0x0C, 0x0D, 0x20}.contains(header[start])) {
    start++;
  }
  final rest = String.fromCharCodes(header.skip(start).take(16)).toLowerCase();
  if (rest.startsWith('<!--') || rest.startsWith('<?xml')) {
    return true;
  }
  for (final tag in _sniffedTags) {
    if (rest.startsWith(tag) &&
        rest.length > tag.length &&
        (rest[tag.length] == ' ' || rest[tag.length] == '>')) {
      return true;
    }
  }
  return false;
}

/// The tags WHATWG's sniffing reads as HTML, and `<svg`.
const _sniffedTags = [
  '<!doctype html', '<html', '<head', '<script', '<iframe', '<h1', '<div', //
  '<font', '<table', '<a', '<style', '<title', '<b', '<body', '<br', '<p', //
  '<svg',
];

/// Spatie's `FileIsTooBig` message, for a file of [size] bytes over [max].
/// Not exported.
FileCannotBeAdded fileTooBig(int size, int max) => FileCannotBeAdded(
  'File has a size of ${humanReadableFileSize(size)} which is greater than '
  'the maximum allowed ${humanReadableFileSize(max)}',
);

/// For a file of more bytes than [max], whose size nobody has told.
FileCannotBeAdded _pastLimit(int max) => FileCannotBeAdded(
  'File has a size greater than the maximum allowed '
  '${humanReadableFileSize(max)}',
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

  /// The UUIDs of the media in this isolate that have a row and wait for
  /// their file. A list: claims of one presigned upload at once share one,
  /// and each takes its own away.
  static final List<String> _unfinished = [];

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
  ///
  /// When the conversions made while the file is added (its `nonQueued()`
  /// ones, and its queued ones when the default queue connection is
  /// `sync`) would find `MEDIA_CONVERSION_MAX_QUEUE` turns waiting, the
  /// file is refused with a [ConversionQueueFullException] before anything
  /// is written and before the collection's size limit removes older
  /// media. Past that check, those conversions take urgent turns and wait
  /// however many turns wait.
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
    // The first bytes, read when the type is not known yet, or when the
    // name check needs to see whether the content starts as markup: under
    // a name of no known type, whatever type was read (markup followed by
    // a NUL is binary to the content check, a page to a browser).
    Uint8List? header;
    Uint8List? bytes;
    if (mimeType == null ||
        (config.checkNameMatchesContent &&
            mimeTypeOf(fileName) == 'application/octet-stream')) {
      final read = _read;
      if (read != null) {
        bytes = await read();
        header = bytes.length > UploadedFile.headerLength
            ? Uint8List.sublistView(bytes, 0, UploadedFile.headerLength)
            : bytes;
      } else if (copyOnDisk) {
        header = await readHeader(_open!());
      } else {
        sniffed = await Sniffed.read(_open!(), max: config.maxFileSize);
        header = sniffed.header;
      }
      mimeType ??= detectMimeType(header);
    }
    final uuid = Str.uuid();
    final Media media;
    try {
      if (knownSize != null) {
        _guardAccepted(mediaCollection, fileName, knownSize, mimeType);
      }
      if (config.checkNameMatchesContent) {
        guardNameMatchesContent(fileName, mimeType, header ?? const []);
      }
      media = _newMedia(
        mediaCollection,
        fileName: fileName,
        mimeType: mimeType,
        diskName: diskName,
        size: knownSize ?? 0,
        uuid: uuid,
      );
      // Before anything is stored: a full queue leaves nothing behind.
      checkUploadConversionRoom(_subject, media);
      _unfinished.add(uuid);
      await media.save();
    } on Object {
      _unfinished.remove(uuid);
      await sniffed?.cancel();
      rethrow;
    }
    // The type read from the content, not the name's: S3 serves the
    // object with it (Spatie's `ContentType` header).
    final options = DiskWriteOptions(contentType: mimeType);
    try {
      final read = _read;
      if (copyOnDisk) {
        await target.copyWithOptions(_sourcePath!, media.path(), options);
      } else if (read != null) {
        await target.putWithOptions(
          media.path(),
          bytes ?? await read(),
          options,
        );
      } else {
        var count = 0;
        await target.putStreamWithOptions(
          media.path(),
          _limited(
            sniffed?.stream ?? _open!(),
            config.maxFileSize,
            (total) => count = total,
          ),
          options,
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
      // The last moment to undo it; what follows is done to its end.
      CancellationToken.current?.throwIfCancelled();
    } on Object {
      await sniffed?.cancel();
      // No row without its file, no file without its row.
      try {
        await CancellationToken.uncancellable(
          () => target.deleteDirectory(media.directory),
        );
      } on Object {
        // The disk failed again: the row still goes, and the error that
        // stopped the write is the one thrown.
      }
      await CancellationToken.uncancellable(
        () => Media.query().whereKey(media.id).builder.delete(),
      );
      rethrow;
    } finally {
      _unfinished.remove(uuid);
    }
    return CancellationToken.uncancellable(
      () => _stored(media, mediaCollection),
    );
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
    // ignore: invalid_use_of_internal_member (asked for these files)
    DB.manager.afterRollbackOn(
      Media.definition.connection,
      () => _forgetFiles(media),
    );
    rememberLoadedMedia(_subject, media);
    try {
      await _applyCollectionSizeLimit(collection, media);
      await performUploadConversions(media, _subject);
    } on Object {
      try {
        await _rowOf(media);
      } on Object {
        // The error that stopped the conversions is the one thrown.
      }
      rethrow;
    }
    // A queued conversion on the sync queue updated another instance of
    // the row.
    final stored = await _rowOf(media);
    if (stored == null) {
      return media;
    }
    rememberOwner(stored, _subject);
    rememberLoadedMedia(_subject, stored);
    return stored;
  }

  /// The row of [media] now. When it was deleted while its file was written,
  /// as by a newer upload to a single-file collection, whoever did found no
  /// file to delete: the files go here, and the answer is null.
  Future<Media?> _rowOf(Media media) async {
    final stored = await Media.query().whereKey(media.id).first();
    if (stored == null) {
      forgetLoadedMedia(_subject, {media.id});
      // ignore: invalid_use_of_internal_member (asked for these files)
      await DB.manager.afterCommitOn(
        Media.definition.connection,
        media.removeFiles,
      );
    }
    return stored;
  }

  /// Deletes the files of [media], whose row a rollback took away, unless
  /// nobody knows that it did, or its number belongs to a row. SQLite gives a number again: there it
  /// happens in a transaction, so that no other row gets it while the files
  /// go. The other databases do not, and a slow disk would hold a connection.
  static Future<void> _forgetFiles(Media media) async {
    if (filesStayOf(media)) {
      return;
    }
    final db = DB.manager;
    final connection = Media.definition.connection;
    Future<void> forget(Future<void> Function() remove) async {
      if (!await Media.query().whereKey(media.id).exists()) {
        await remove();
      }
    }

    if ((await db.executor(connection)).dialect != SqlDialect.sqlite) {
      return forget(media.removeFiles);
    }
    await db.transaction(
      () => forget(
        // Not idle while the disk is slow, or the transaction would be given
        // up with the files half gone.
        // ignore: invalid_use_of_internal_member (asked for these files)
        () => db.asActivity(media.removeFiles, connection: connection),
      ),
      connection: connection,
    );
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
    final stagedHeader = await readHeader(target.readStream(claim.path));
    final mimeType = detectMimeType(stagedHeader);
    _guardAccepted(mediaCollection, fileName, staged, mimeType);
    if (config.checkNameMatchesContent) {
      guardNameMatchesContent(fileName, mimeType, stagedHeader);
    }
    final media = _newMedia(
      mediaCollection,
      fileName: fileName,
      mimeType: mimeType,
      diskName: diskName,
      size: staged,
      uuid: claim.uuid,
    );
    checkUploadConversionRoom(_subject, media);
    _unfinished.add(claim.uuid);
    try {
      // The row comes before the copy, and its UUID is unique: of claims
      // racing past the check above, only one gets a row, and only it
      // writes to its own media path.
      await media.save();
    } on Object catch (error) {
      _unfinished.remove(claim.uuid);
      if (error is UniqueConstraintViolationException) {
        throw FileCannotBeAdded('The upload was already added.');
      }
      rethrow;
    }
    try {
      // With the type that was checked: the staged object has the form's.
      await target.copyWithOptions(
        claim.path,
        media.path(),
        DiskWriteOptions(contentType: mimeType),
      );
      final size = await target.size(media.path());
      if (size > limit) {
        throw fileTooBig(size, limit);
      }
      final copiedHeader = await readHeader(target.readStream(media.path()));
      final copiedType = detectMimeType(copiedHeader);
      _guardAccepted(mediaCollection, fileName, size, copiedType);
      if (config.checkNameMatchesContent) {
        // Text replaced by text that starts as markup has the same type.
        guardNameMatchesContent(fileName, copiedType, copiedHeader);
      }
      if (copiedType != mimeType) {
        // Replaced in between: the copy was stored with the type of
        // another content.
        throw FileCannotBeAdded(
          'The uploaded file changed while it was added: it was $mimeType, '
          'it is $copiedType.',
        );
      }
      if (size != staged) {
        media.setAttr('size', size);
        await media.save();
      }
      CancellationToken.current?.throwIfCancelled(); // As in [_store].
    } on Object {
      try {
        await CancellationToken.uncancellable(
          () => target.deleteDirectory(media.directory),
        );
      } on Object {
        // The error that stopped the copy is the one thrown.
      }
      await CancellationToken.uncancellable(
        () => Media.query().whereKey(media.id).builder.delete(),
      );
      rethrow;
    } finally {
      _unfinished.remove(claim.uuid);
    }
    return CancellationToken.uncancellable(() async {
      // Not before the commit: a rollback takes the media away again.
      // ignore: invalid_use_of_internal_member (asked for these files)
      await DB.manager.afterCommitOn(Media.definition.connection, () async {
        try {
          await target.delete(claim.path);
        } on Object {
          // Added: the row's UUID refuses the token from now on, and the
          // lifecycle rule removes the staged file.
        }
      });
      return _stored(media, mediaCollection);
    });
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
        throw _pastLimit(max);
      }
      yield chunk;
    }
    done(count);
  }

  /// Keeps [added] and the newest other media of the collection, up to
  /// `collectionSizeLimit` with it, as far as [added]: one added later may
  /// still wait for its file, and applies the limit itself once it has it.
  /// One added before that still waits for its file does not count, for it
  /// may never get it; the collection then holds one more until the next is
  /// added.
  Future<void> _applyCollectionSizeLimit(
    MediaCollection collection,
    Media added,
  ) async {
    final limit = collection.collectionSizeLimit;
    if (limit == null) {
      return;
    }
    // Before the rows are read: one that ends meanwhile is unfinished there.
    final unfinished = {..._unfinished};
    // From the database, as Spatie's `$this->subject->fresh()->getMedia()`:
    // a loaded relation misses what another instance of the model added.
    final items = await _subject
        .media()
        .where('collection_name', collection.name)
        .where('id', '<=', added.id)
        .orderBy('order_column')
        .orderBy('id')
        .get();
    if (items.length <= limit) {
      return;
    }
    final keep = {added.id};
    var finished = 1;
    for (final item in items.reversed) {
      if (finished >= limit) {
        break;
      }
      if (keep.add(item.id) &&
          !unfinished.contains(item.uuid) &&
          await _hasItsFile(item)) {
        finished++;
      }
    }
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

  /// Whether [media] is not the row of a stream that another isolate or
  /// process still reads: that has the size 0 until its file is there. The
  /// disk is asked only for those.
  static Future<bool> _hasItsFile(Media media) async {
    if (media.size != 0) {
      return true;
    }
    try {
      return await Storage.disk(media.disk).size(media.path()) == 0;
    } on Object {
      return false; // Not there, or the disk does not say.
    }
  }

  /// The default name of the media. Without a NUL, which a client can send
  /// (`filename*=UTF-8''a%00.txt`) and PostgreSQL does not store.
  static String _withoutExtension(String fileName) {
    final name = fileName.replaceAll('\x00', '');
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? name : name.substring(0, dot);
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

/// The first [UploadedFile.headerLength] bytes of [source]; the rest is not
/// read. Not exported.
Future<Uint8List> readHeader(Stream<List<int>> source) async {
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

  /// Reads the first bytes of [source]; the rest waits for [stream]. More
  /// than [max] among them are refused with [FileCannotBeAdded], without
  /// waiting for the next.
  static Future<Sniffed> read(
    Stream<List<int>> source, {
    required int max,
  }) async {
    final rest = StreamIterator(source);
    final chunks = <List<int>>[];
    var length = 0;
    try {
      while (length < UploadedFile.headerLength && await rest.moveNext()) {
        chunks.add(rest.current);
        length += rest.current.length;
        if (length > max) {
          throw _pastLimit(max);
        }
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
