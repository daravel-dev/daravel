// Follows spatie/laravel-medialibrary and spatie/image, Copyright (c)
// Spatie bvba, MIT License: see THIRD_PARTY_NOTICES.md.
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'collection.dart';
import 'interacts_with_media.dart';
import 'media.dart';
import 'media_library.dart';

/// Thrown when a file cannot be added: too big, a disallowed file name, or
/// refused by its collection.
final class FileCannotBeAdded extends DaravelException {
  /// A file that cannot be added: [message].
  FileCannotBeAdded(super.message);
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
/// JavaScript from: plain text, JSON, or nothing.
bool _isText(String mimeType) => const {
  'text/plain',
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
final class FileAdder {
  /// Adds a file to a model's collection.
  FileAdder(
    this._subject, {
    required String fileName,
    required this._size,
    required this._mimeType,
    required this._read,
  }) : _fileName = fileName,
       _mediaName = _withoutExtension(fileName);

  final InteractsWithMedia _subject;
  String _fileName;
  final int _size;
  final String _mimeType;
  final Future<Uint8List> Function() _read;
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
    if (_size > config.maxFileSize) {
      throw FileCannotBeAdded(
        'File has a size of ${humanReadableFileSize(_size)} which is greater '
        'than the maximum allowed ${humanReadableFileSize(config.maxFileSize)}',
      );
    }
    final fileName = sanitizeFileName(
      _fileName,
      disallowed: config.disallowedExtensions,
    );
    final mediaCollection = _subject.mediaCollection(collection);
    final pending = PendingFile(
      name: fileName,
      size: _size,
      mimeType: _mimeType,
    );
    if (!mediaCollection.accepts(pending)) {
      throw FileCannotBeAdded(
        'The file with properties `name: $fileName, size: $_size, mime: '
        '$_mimeType` was not accepted into the collection named '
        '`$collection` of model `${_subject.runtimeType}` with id '
        '`${_subject.key}`',
      );
    }
    // The first bytes, read when the name check needs to see whether the
    // content starts as markup: under a name of no known type, whatever
    // type was read (markup followed by a NUL is binary to the content
    // check, a page to a browser).
    Uint8List? header;
    Uint8List? bytes;
    if (config.checkNameMatchesContent &&
        mimeTypeOf(fileName) == 'application/octet-stream') {
      bytes = await _read();
      header = bytes.length > UploadedFile.headerLength
          ? Uint8List.sublistView(bytes, 0, UploadedFile.headerLength)
          : bytes;
    }
    if (config.checkNameMatchesContent) {
      guardNameMatchesContent(fileName, _mimeType, header ?? const []);
    }
    final diskName = disk ?? mediaCollection.diskName ?? config.diskName;
    final media = Media()
      ..setAttr('model_type', Relation.morphClassOf(_subject.modelDefinition))
      ..setAttr('model_id', _subject.key)
      ..setAttr('collection_name', collection)
      ..setAttr('name', _mediaName)
      ..setAttr('file_name', fileName)
      ..setAttr('mime_type', _mimeType)
      ..setAttr('disk', diskName)
      ..setAttr(
        'conversions_disk',
        mediaCollection.conversionsDiskName ?? diskName,
      )
      ..setAttr('size', _size)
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
    try {
      await Storage.disk(diskName).put(media.path(), bytes ?? await _read());
    } catch (_) {
      // No row without its file.
      await Media.query().whereKey(media.id).builder.delete();
      rethrow;
    }
    await _applyCollectionSizeLimit(mediaCollection);
    await MediaLibrary.performConversions(media, owner: _subject);
    // A queued conversion on the sync queue updated another instance of
    // the row.
    return await Media.query().whereKey(media.id).first() ?? media;
  }

  /// Keeps the newest `collectionSizeLimit` media of the collection.
  Future<void> _applyCollectionSizeLimit(MediaCollection collection) async {
    final limit = collection.collectionSizeLimit;
    if (limit == null) {
      return;
    }
    final items = await _subject.getMedia(collection.name);
    if (items.length <= limit) {
      return;
    }
    final keep = items.reversed.take(limit).map((m) => m.id).toSet();
    for (final item in items) {
      if (!keep.contains(item.id)) {
        await item.delete();
      }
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
