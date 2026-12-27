import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mime/mime.dart' as mime;
import 'package:path/path.dart' as p;

import '../foundation/slashes.dart';
import '../foundation/container.dart';
import '../foundation/untrusted_json.dart';
import '../storage/storage.dart';

/// A file sent in a `multipart/form-data` request (Laravel's
/// `Illuminate\Http\UploadedFile`).
///
/// The upload is streamed to a temporary file while the request is parsed
/// (deleted once the response is sent); its first bytes are kept to detect
/// the real type. [clientName] and [clientMimeType] come from the client and
/// must not be trusted; [mimeType] and [extension] are read from the content,
/// as Laravel's `getMimeType()` and `guessExtension()` are.
final class UploadedFile {
  UploadedFile._({
    required this.clientName,
    required this.clientMimeType,
    required this.size,
    required this._header,
    this.path,
    this._bytes,
  });

  /// An upload held in memory (tests, generated files).
  factory UploadedFile.fromBytes(
    List<int> bytes, {
    required String name,
    String? mimeType,
  }) {
    final data = Uint8List.fromList(bytes);
    return UploadedFile._(
      clientName: name,
      clientMimeType: mimeType ?? 'application/octet-stream',
      size: data.length,
      header: Uint8List.sublistView(data, 0, min(data.length, headerLength)),
      bytes: data,
    );
  }

  /// An upload that was streamed to [path] (used by the multipart parser).
  factory UploadedFile.temporary({
    required String path,
    required String clientName,
    required String clientMimeType,
    required int size,
    required List<int> header,
  }) => UploadedFile._(
    clientName: clientName,
    clientMimeType: clientMimeType,
    size: size,
    header: Uint8List.fromList(header),
    path: path,
  );

  /// Fake uploads for tests (`UploadedFile::fake()`).
  static const UploadedFileFactory fake = UploadedFileFactory._();

  /// How many leading bytes are kept for type detection.
  static const int headerLength = 64 * 1024;

  /// The file name the client sent (`getClientOriginalName`).
  final String clientName;

  /// The MIME type the client claimed (`getClientMimeType`).
  final String clientMimeType;

  /// Size in bytes.
  final int size;

  /// Temporary file holding the content (`null` for in-memory uploads).
  final String? path;

  final Uint8List _header;
  final Uint8List? _bytes;
  String? _mimeType;

  /// The extension of [clientName], lower-cased, without the dot
  /// (`getClientOriginalExtension`).
  String get clientExtension =>
      p.extension(clientName).replaceFirst('.', '').toLowerCase();

  /// The type detected from the content (`getMimeType`), never from the
  /// name: `application/octet-stream` when it cannot be recognised.
  String get mimeType => _mimeType ??= _detect();

  String _detect() {
    final bytes = _bytes;
    if (bytes != null) {
      return detectMimeType(
        _header,
        readAt: (offset, length) => offset >= bytes.length
            ? null
            : Uint8List.sublistView(
                bytes,
                offset,
                min(bytes.length, offset + length),
              ),
      );
    }
    final file = path;
    if (file == null) {
      return detectMimeType(_header);
    }
    // Opened only when the header is an OLE2 file whose directory lies past
    // it, and closed at once.
    RandomAccessFile? opened;
    try {
      return detectMimeType(
        _header,
        readAt: (offset, length) {
          try {
            final raf = opened ??= File(file).openSync();
            raf.setPositionSync(offset);
            return raf.readSync(length);
          } on FileSystemException {
            return null;
          }
        },
      );
    } finally {
      opened?.closeSync();
    }
  }

  /// The extension that matches [mimeType] (`guessExtension`), or `null`.
  String? get extension => extensionForMimeType(mimeType);

  /// The whole content.
  Future<Uint8List> bytes() async => _bytes ?? await File(path!).readAsBytes();

  /// The whole content, read synchronously (fakes and small files).
  Uint8List readAsBytesSync() => _bytes ?? File(path!).readAsBytesSync();

  /// The content as UTF-8 text (`getContent`).
  Future<String> text() async => utf8.decode(await bytes());

  /// The content as a stream.
  Stream<List<int>> openRead() {
    final bytes = _bytes;
    return bytes != null ? Stream.value(bytes) : File(path!).openRead();
  }

  /// A random 40-character name with the detected extension (`hashName`).
  String hashName([String? directory]) {
    final ext = extension ?? clientExtension;
    final name = '${_randomName()}${ext.isEmpty ? '' : '.$ext'}';
    return directory == null || directory.isEmpty
        ? name
        : _join(directory, name);
  }

  /// Stores the file under [directory] with a [hashName] on [disk] (the
  /// default disk when `null`) and returns its path (`store`).
  Future<String> store(String directory, {String? disk}) =>
      storeAs(directory, hashName(), disk: disk);

  /// Stores the file as [directory]/[name] on [disk] and returns the path
  /// (`storeAs`). [name] is not checked: never pass [clientName] unchanged.
  Future<String> storeAs(String directory, String name, {String? disk}) async {
    final target = _join(directory, name);
    final storage = Container.current.make<StorageManager>();
    await storage.disk(disk).putStream(target, openRead());
    return target;
  }

  /// Deletes the temporary file (done automatically after the response).
  Future<void> delete() async {
    final file = path == null ? null : File(path!);
    if (file != null && await file.exists()) {
      try {
        await file.delete();
      } on PathNotFoundException {
        // Moved or deleted by something else in the meantime.
      }
    }
  }

  @override
  String toString() => 'UploadedFile($clientName, $size bytes)';

  static String _join(String directory, String name) {
    final dir = trimSlashes(directory);
    return dir.isEmpty ? name : '$dir/$name';
  }

  static final Random _random = Random.secure();
  static const String _alphabet =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';

  static String _randomName() => String.fromCharCodes([
    for (var i = 0; i < 40; i++)
      _alphabet.codeUnitAt(_random.nextInt(_alphabet.length)),
  ]);
}

/// `UploadedFile.fake` helpers.
final class UploadedFileFactory {
  const UploadedFileFactory._();

  /// A file of [kilobytes] KB (zero bytes) named [name].
  UploadedFile create(String name, {int kilobytes = 0, String? mimeType}) =>
      UploadedFile.fromBytes(
        Uint8List(kilobytes * 1024),
        name: name,
        mimeType: mimeType,
      );

  /// A file with [content] (text is UTF-8).
  UploadedFile withContent(String name, Object content, {String? mimeType}) =>
      UploadedFile.fromBytes(
        content is String ? utf8.encode(content) : content as List<int>,
        name: name,
        mimeType: mimeType,
      );

  /// A valid 1x1 image: PNG, or GIF when [name] ends in `.gif`, padded to
  /// [kilobytes] KB when given.
  UploadedFile image(String name, {int kilobytes = 0}) {
    final gif = name.toLowerCase().endsWith('.gif');
    final base = gif ? _gif : _png;
    final bytes = Uint8List(max(base.length, kilobytes * 1024))
      ..setRange(0, base.length, base);
    return UploadedFile.fromBytes(
      bytes,
      name: name,
      mimeType: gif ? 'image/gif' : 'image/png',
    );
  }

  static final Uint8List _png = base64.decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
    '60e6kgAAAABJRU5ErkJggg==',
  );
  static final Uint8List _gif = base64.decode(
    'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
  );
}

/// Detects a MIME type from the first bytes of a file, never from its name:
/// `package:mime` signatures plus BMP, SVG, ZIP-based documents (Office Open
/// XML, OpenDocument), OLE2 compound files and plain text.
///
/// An OLE2 compound file (the container of `.xls`, `.doc`, `.ppt` and of
/// password-protected Office files) is typed by the names in its
/// directory, as libmagic's `readcdf.c` does, the first one that says in
/// directory order among the streams at its root (not storages, nor the
/// streams of an embedded object): a `Workbook` or `Book` stream is
/// `application/vnd.ms-excel`, `WordDocument` is `application/msword`,
/// `PowerPoint Document` is `application/vnd.ms-powerpoint`, and an
/// `EncryptedPackage` stream is `application/encrypted`. Any other, or one
/// whose directory cannot be read, is `application/x-ole-storage`. Unlike
/// libmagic, the summary information is not read, only the root's streams
/// count and names are compared whole, not as substrings.
///
/// The directory may lie past [header]: `readAt(offset, length)` reads
/// that many bytes from `offset` of the whole file (fewer, or null, past
/// its end); without [readAt] only what [header] holds is read. At most
/// 128 sectors of the directory and of the DIFAT are read.
///
/// Text is decided as libmagic (PHP's `finfo`) decides it: UTF-8, UTF-16
/// with a byte order mark, and 8-bit text such as ISO-8859-1 or
/// Windows-1252 are text; a NUL, a DEL or a C0 control other than BEL, BS,
/// HT, LF, VT, FF, CR and ESC makes the content binary
/// (`application/octet-stream`), unless it is a whole JSON object or array,
/// which libmagic tests apart from text. Text that is not an SVG, PDF,
/// page, XML or JSON is `text/csv` when libmagic's CSV test, in the form
/// every PHP 8.2 to 8.5 build agrees on, calls it CSV, and `text/plain`
/// otherwise.
String detectMimeType(
  List<int> header, {
  List<int>? Function(int offset, int length)? readAt,
}) {
  if (header.isEmpty) {
    return 'application/x-empty';
  }
  bool startsWith(List<int> signature) =>
      header.length >= signature.length &&
      Iterable<int>.generate(signature.length)
          .every((i) => header[i] == signature[i]);

  if (startsWith(_oleSignature)) {
    return _oleType(header, readAt);
  }

  if (startsWith(const [0x42, 0x4D]) && header.length > 14) {
    return 'image/bmp';
  }
  if (startsWith(const [0x50, 0x4B, 0x03, 0x04])) {
    return _zipDocumentType(header);
  }
  // An empty path disables the extension fallback.
  final known = mime.lookupMimeType('', headerBytes: header);
  if (known != null) {
    return known;
  }
  if (startsWith(const [0x1F, 0x8B])) {
    return 'application/gzip';
  }
  final utf16 = _utf16Text(header);
  final text = utf16 ?? _asText(header);
  if (text == null) {
    // libmagic's JSON test does not depend on its text test: JSON holding a
    // DEL in a string is JSON.
    return _isJson(_decodeBytes(header))
        ? 'application/json'
        : 'application/octet-stream';
  }
  final start = text.trimLeft().toLowerCase();
  if (start.startsWith('<svg') ||
      (start.startsWith('<?xml') && start.contains('<svg'))) {
    return 'image/svg+xml';
  }
  if (start.startsWith('%pdf')) {
    return 'application/pdf';
  }
  if (start.startsWith('<!doctype html') || start.startsWith('<html')) {
    return 'text/html';
  }
  if (start.startsWith('<?xml')) {
    return 'text/xml';
  }
  // libmagic's is_json.c reads the bytes, and UTF-16 JSON, with a NUL in
  // every ASCII character, is text to it.
  if (utf16 == null && _isJson(text)) {
    return 'application/json';
  }
  if (_isCsv(text)) {
    return 'text/csv';
  }
  return 'text/plain';
}

/// The first eight bytes of an OLE2 compound file (MS-CFB).
const List<int> _oleSignature = [
  0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, //
];

/// The most sectors [_oleType] reads from each chain, the directory's and
/// the DIFAT's: a file that claims more, or a chain that loops, ends the
/// walk with what was found.
const int _oleMaxSectors = 128;

/// The type of the OLE2 compound file starting with [header]: see
/// [detectMimeType].
String _oleType(
  List<int> header,
  List<int>? Function(int offset, int length)? readAt,
) {
  const unknown = 'application/x-ole-storage';
  if (header.length < 512) {
    return unknown;
  }
  final head = ByteData.sublistView(Uint8List.fromList(header.sublist(0, 512)));
  int u32(ByteData data, int at) => data.getUint32(at, Endian.little);
  final shift = head.getUint16(30, Endian.little);
  if (shift != 9 && shift != 12) {
    return unknown;
  }
  final size = 1 << shift;
  final perSector = size ~/ 4;

  /// [length] bytes at [offset] of the file, or null when it ends before.
  ByteData? read(int offset, int length) {
    List<int>? bytes;
    if (offset + length <= header.length) {
      bytes = header.sublist(offset, offset + length);
    } else {
      bytes = readAt?.call(offset, length);
    }
    if (bytes == null || bytes.length < length) {
      return null;
    }
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }

  // Regular sector ids stop below 0xFFFFFFFA (MAXREGSECT).
  bool regular(int sector) => sector < 0xFFFFFFFA;
  int offsetOf(int sector) => (sector + 1) * size;

  // The FAT's own sectors: 109 in the header, the rest along the DIFAT.
  final fatSectors = <int>[for (var i = 0; i < 109; i++) u32(head, 76 + i * 4)];
  var difat = u32(head, 68);
  for (var n = 0; regular(difat) && n < _oleMaxSectors; n++) {
    final data = read(offsetOf(difat), size);
    if (data == null) {
      break;
    }
    for (var i = 0; i < perSector - 1; i++) {
      fatSectors.add(u32(data, i * 4));
    }
    difat = u32(data, size - 4);
  }

  /// The sector after [sector] in its chain, or null.
  int? next(int sector) {
    final index = sector ~/ perSector;
    if (index >= fatSectors.length || !regular(fatSectors[index])) {
      return null;
    }
    final entry = read(
      offsetOf(fatSectors[index]) + (sector % perSector) * 4,
      4,
    );
    return entry == null ? null : u32(entry, 0);
  }

  // Every entry read, by its index: its type, name and red-black tree
  // links (left sibling, right sibling, child).
  final entries = <(int, String, int, int, int)>[];
  final seen = <int>{};
  var sector = u32(head, 48);
  while (regular(sector) && seen.length < _oleMaxSectors && seen.add(sector)) {
    final data = read(offsetOf(sector), size);
    if (data == null) {
      break;
    }
    for (var at = 0; at + 128 <= size; at += 128) {
      final length = data.getUint16(at + 64, Endian.little);
      entries.add((
        data.getUint8(at + 66),
        // 1 to 31 characters and the terminating NUL.
        length >= 4 && length <= 64
            ? String.fromCharCodes([
                for (var i = 0; i < length ~/ 2 - 1; i++)
                  data.getUint16(at + i * 2, Endian.little),
              ])
            : '',
        u32(data, at + 68),
        u32(data, at + 72),
        u32(data, at + 76),
      ));
    }
    sector = next(sector) ?? 0xFFFFFFFE;
  }
  // The streams at the root (a storage named so is not one, nor is a
  // stream of an embedded object's storage), in directory order: the tree
  // under the root's child, walked once per entry.
  final atRoot = <int>{};
  if (entries.isNotEmpty && entries.first.$1 == 5) {
    final pending = [entries.first.$5];
    while (pending.isNotEmpty) {
      final index = pending.removeLast();
      if (index >= entries.length || !atRoot.add(index)) {
        continue;
      }
      final (_, _, left, right, _) = entries[index];
      pending
        ..add(left)
        ..add(right);
    }
  }
  final names = [
    for (var i = 0; i < entries.length; i++)
      if (atRoot.contains(i) && entries[i].$1 == 2) entries[i].$2,
  ];
  for (final name in names) {
    switch (name.toLowerCase()) {
      case 'workbook' || 'book':
        return 'application/vnd.ms-excel';
      case 'worddocument':
        return 'application/msword';
      case 'powerpoint document':
        return 'application/vnd.ms-powerpoint';
    }
  }
  if (names.contains('EncryptedPackage')) {
    return 'application/encrypted';
  }
  return unknown;
}

/// Whether [text] is a whole JSON object or array, as libmagic's `is_json.c`
/// asks (a lone string, number or constant is not JSON for it). A header cut
/// at 64 KiB is not whole JSON, so a larger JSON file is text here, where
/// PHP reads up to 1 MiB (7 MiB from PHP 8.4). [jsonDecode] is stricter
/// than libmagic in one way: a raw control character inside a string fails
/// it.
bool _isJson(String text) {
  final start = text.trimLeft();
  if (!start.startsWith('{') && !start.startsWith('[')) {
    return false;
  }
  try {
    decodeUntrustedJsonText(text);
    return true;
  } on FormatException {
    return false;
  }
}

String _zipDocumentType(List<int> header) {
  final content = latin1.decode(header, allowInvalid: true);
  // OpenDocument stores its type uncompressed in the first entry.
  final odf = RegExp(r'mimetypeapplication/vnd\.oasis\.opendocument\.[a-z.]+')
      .firstMatch(content);
  if (odf != null) {
    return odf.group(0)!.substring('mimetype'.length);
  }
  if (content.contains('[Content_Types].xml') || content.contains('_rels/')) {
    if (content.contains('word/')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (content.contains('xl/')) {
      return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    }
    if (content.contains('ppt/')) {
      return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    }
  }
  return 'application/zip';
}

/// The header, when it is not UTF-16 (see [_utf16Text]), as text, or
/// `null` when libmagic would call it binary (`file_encoding` in
/// encoding.c, as PHP 8.2 to 8.5 bundle it): bytes that are all text in its
/// table, read as UTF-8 when they are UTF-8 and as ISO-8859-1 when they are
/// not, as libmagic falls back to "ISO-8859" and "Non-ISO extended-ASCII"
/// text. Its last fallback, EBCDIC text, is not mirrored: such a file is
/// binary here, which is stricter.
String? _asText(List<int> header) {
  if (header.any(_neverText)) {
    return null;
  }
  return _decodeBytes(header);
}

/// [header] as UTF-8 when it is UTF-8, else as ISO-8859-1.
String _decodeBytes(List<int> header) {
  // A header cut at exactly headerLength may end inside a character: those
  // bytes are left out. libmagic's looks_utf8 forgives a cut at the end of
  // any buffer (once it has seen another multi-byte character); here only
  // that cut is forgiven, so a shorter file ending inside a character is
  // not UTF-8. A malformed byte anywhere else means the text is not UTF-8
  // either.
  final cut = header.length == UploadedFile.headerLength
      ? _cutCharacter(header)
      : 0;
  try {
    return utf8.decode(
      cut == 0 ? header : header.sublist(0, header.length - cut),
    );
  } on FormatException {
    return latin1.decode(header);
  }
}

/// Whether libmagic's `text_chars` table marks [byte] as never appearing
/// in text (F): NUL to ACK, SO to SUB, FS to US, and DEL. BEL, BS, HT, LF,
/// VT, FF, CR and ESC are text, and so is every byte from 0x80 (ISO-8859
/// or non-ISO extended ASCII, such as Windows-1252).
bool _neverText(int byte) =>
    byte < 0x07 ||
    (byte >= 0x0E && byte <= 0x1F && byte != 0x1B) ||
    byte == 0x7F;

/// How many bytes at the end of [bytes] begin a UTF-8 character whose
/// other bytes are missing: 1 to 3, or 0 when the end is a whole character
/// or is malformed (a byte no character starts with, or a second byte out
/// of the lead byte's range, as libmagic's `accept_ranges`).
int _cutCharacter(List<int> bytes) {
  final end = bytes.length;
  for (var k = 1; k <= 3 && k <= end; k++) {
    final lead = bytes[end - k];
    if (lead & 0xC0 == 0x80) {
      continue;
    }
    final length = switch (lead) {
      >= 0xC2 && <= 0xDF => 2,
      >= 0xE0 && <= 0xEF => 3,
      >= 0xF0 && <= 0xF4 => 4,
      _ => 0,
    };
    if (length <= k) {
      return 0;
    }
    if (k > 1) {
      final second = bytes[end - k + 1];
      final (low, high) = switch (lead) {
        0xE0 => (0xA0, 0xBF),
        0xED => (0x80, 0x9F),
        0xF0 => (0x90, 0xBF),
        0xF4 => (0x80, 0x8F),
        _ => (0x80, 0xBF),
      };
      if (second < low || second > high) {
        return 0;
      }
    }
    return k;
  }
  return 0;
}

/// [header] decoded as UTF-16 when it starts with a byte order mark and
/// libmagic's `looks_ucs16` (PHP 8.3 to 8.5; PHP 8.2's refuses only
/// U+FFFE of these) calls it text: no U+FFFE, U+FFFF or U+FDD0 to
/// U+FDEF, surrogates in pairs (a high one may end the buffer), and no
/// character below U+0080 that its table marks as never in text, U+0000
/// included. `null` otherwise.
String? _utf16Text(List<int> header) {
  if (header.length < 2) {
    return null;
  }
  final bool big;
  if (header[0] == 0xFF && header[1] == 0xFE) {
    big = false;
  } else if (header[0] == 0xFE && header[1] == 0xFF) {
    big = true;
  } else {
    return null;
  }
  final units = <int>[];
  var afterHigh = false;
  for (var i = 2; i + 1 < header.length; i += 2) {
    final unit = big
        ? header[i] << 8 | header[i + 1]
        : header[i + 1] << 8 | header[i];
    final low = unit >= 0xDC00 && unit <= 0xDFFF;
    if (unit >= 0xFFFE ||
        (unit >= 0xFDD0 && unit <= 0xFDEF) ||
        afterHigh != low ||
        (unit < 0x80 && _neverText(unit))) {
      return null;
    }
    afterHigh = unit >= 0xD800 && unit <= 0xDBFF;
    units.add(unit);
  }
  return String.fromCharCodes(units);
}

/// Whether [text] is CSV as libmagic's `is_csv.c` reads it, in the form
/// every PHP 8.2 to 8.5 build agrees on: the lines ended by a newline (up
/// to ten) all hold the same number of commas, at least two, outside
/// double quotes, and there are at least three such lines. A comma inside
/// quotes (`""` is a quote) does not count, nor does a newline.
bool _isCsv(String text) {
  var commas = 0;
  var expected = 0;
  var lines = 0;
  for (var i = 0; i < text.length; i++) {
    switch (text.codeUnitAt(i)) {
      case 0x22: // "
        i = _afterQuoted(text, i + 1) - 1;
      case 0x2C: // ,
        commas++;
      case 0x0A: // \n
        lines++;
        if (lines == 10) {
          return expected > 1 && expected == commas;
        }
        if (expected == 0) {
          if (commas == 0) {
            return false;
          }
          expected = commas;
        } else if (expected != commas) {
          return false;
        }
        commas = 0;
    }
  }
  return expected > 1 && lines > 2;
}

/// The index after the quoted field that starts at [start] (just after its
/// opening quote), as libmagic's `eatquote`: `""` is a quote.
int _afterQuoted(String text, int start) {
  var quote = false;
  for (var i = start; i < text.length; i++) {
    if (text.codeUnitAt(i) != 0x22) {
      if (quote) {
        return i;
      }
    } else {
      quote = !quote;
    }
  }
  return text.length;
}

/// The usual extension for [mimeType] (Symfony's `guessExtension`).
String? extensionForMimeType(String mimeType) => switch (mimeType) {
  'image/jpeg' => 'jpg',
  'image/png' => 'png',
  'image/gif' => 'gif',
  'image/bmp' => 'bmp',
  'image/webp' => 'webp',
  'image/svg+xml' => 'svg',
  'image/tiff' => 'tif',
  'image/heic' => 'heic',
  'application/pdf' => 'pdf',
  'application/zip' => 'zip',
  'application/gzip' => 'gz',
  'application/json' => 'json',
  'text/plain' => 'txt',
  'text/csv' => 'csv',
  'text/html' => 'html',
  'text/xml' => 'xml',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
    'docx',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' => 'xlsx',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
    'pptx',
  'application/vnd.oasis.opendocument.text' => 'odt',
  'application/vnd.oasis.opendocument.spreadsheet' => 'ods',
  'application/vnd.oasis.opendocument.presentation' => 'odp',
  'video/mp4' => 'mp4',
  'audio/mpeg' => 'mp3',
  _ => mime.extensionFromMime(mimeType),
};
