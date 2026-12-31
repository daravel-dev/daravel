import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemException, IOException;
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../foundation/directory_listing.dart';
import '../foundation/env.dart';
import 'body_chunks.dart';
import 'http_exceptions.dart';
import 'request.dart';
import 'uploaded_file.dart';

/// Fields and files of a `multipart/form-data` body.
final class MultipartBody {
  /// The parsed [fields] and [files] of a body.
  const MultipartBody(this.fields, this.files);

  /// Fields and files nested like PHP's `$_POST` + `$_FILES`: `photos[]`
  /// becomes a list of [UploadedFile], `user[name]` a map.
  final Map<String, Object?> fields;

  /// Every uploaded file, for clean-up.
  final List<UploadedFile> files;
}

/// Limits applied while parsing (PHP's `max_input_vars`,
/// `max_file_uploads`; the total size is the request's body limit).
final class MultipartLimits {
  /// Limits on a multipart body.
  const MultipartLimits({
    this.maxParts = 1000,
    this.maxFiles = 20,
    this.maxFieldBytes = 1 << 20,
    this.maxPartHeaderBytes = 16 * 1024,
    this.maxPartHeaders = 100,
  });

  /// The limits from the environment, each defaulting to the constructor's:
  /// `HTTP_MULTIPART_MAX_PARTS` (1 000), `HTTP_MULTIPART_MAX_FILES` (20),
  /// `HTTP_MULTIPART_MAX_FIELD_BYTES` (1 MiB),
  /// `HTTP_MULTIPART_MAX_PART_HEADER_BYTES` (16 KiB) and
  /// `HTTP_MULTIPART_MAX_PART_HEADERS` (100). `0` sets no limit, as for
  /// `HTTP_MAX_BODY`; a negative value is an error at boot.
  factory MultipartLimits.fromEnv(Env env) {
    const defaults = MultipartLimits();
    int read(String name, int fallback) {
      final value = env.integer(name, fallback);
      if (value < 0) {
        throw ArgumentError.value(
          value,
          name,
          'must be a positive number, or 0 for no limit',
        );
      }
      return value == 0 ? unlimited : value;
    }

    return MultipartLimits(
      maxParts: read('HTTP_MULTIPART_MAX_PARTS', defaults.maxParts),
      maxFiles: read('HTTP_MULTIPART_MAX_FILES', defaults.maxFiles),
      maxFieldBytes: read(
        'HTTP_MULTIPART_MAX_FIELD_BYTES',
        defaults.maxFieldBytes,
      ),
      maxPartHeaderBytes: read(
        'HTTP_MULTIPART_MAX_PART_HEADER_BYTES',
        defaults.maxPartHeaderBytes,
      ),
      maxPartHeaders: read(
        'HTTP_MULTIPART_MAX_PART_HEADERS',
        defaults.maxPartHeaders,
      ),
    );
  }

  /// What `0` in the environment stands for: no limit.
  static const int unlimited = 1 << 52;

  /// Whether any limit is off ([unlimited]), for `dartisan doctor`.
  bool get anyUnlimited =>
      maxParts == unlimited ||
      maxFiles == unlimited ||
      maxFieldBytes == unlimited ||
      maxPartHeaderBytes == unlimited ||
      maxPartHeaders == unlimited;

  /// The most parts a body may have; beyond it the body is refused with
  /// 400. PHP's default is 1 020 (`max_multipart_body_parts` -1 is
  /// `max_input_vars` 1 000 + `max_file_uploads` 20), and PHP stops
  /// reading there and keeps the parts read so far; refusing instead never
  /// validates a form cut short.
  final int maxParts;

  /// The most files a body may have.
  final int maxFiles;

  /// The largest field value, in bytes.
  final int maxFieldBytes;

  /// The most bytes of one part's header block, from its delimiter line to
  /// the blank line after its headers: 16 KiB, as busboy (Node's multipart
  /// parser). PHP's parser sets no limit. Beyond it the body is refused
  /// with 400 before the headers are buffered.
  final int maxPartHeaderBytes;

  /// The most header lines of one part (100, as Apache's request header
  /// default); refused like [maxPartHeaderBytes].
  final int maxPartHeaders;
}

/// [contentType] without its parameters: `application/json` of
/// `application/json; charset=utf-8`.
@internal
String mediaTypeOf(String contentType) {
  final end = contentType.indexOf(';');
  return end < 0 ? contentType : contentType.substring(0, end);
}

/// The boundary of a `multipart/form-data` content type, or `null`.
String? multipartBoundary(String? contentType) {
  if (contentType == null) {
    return null;
  }
  final type = contentType.toLowerCase();
  if (!type.startsWith('multipart/form-data')) {
    return null;
  }
  final match = RegExp(
    r'boundary=(?:"([^"]+)"|([^;\s]+))',
    caseSensitive: false,
  ).firstMatch(contentType);
  return match?.group(1) ?? match?.group(2);
}

/// Parses [body] (already limited to the request's maximum size by the
/// caller). Files are written to [tempDirectory]; on any error the files
/// written so far, and the one being written, are deleted.
///
/// A body that ends before its closing boundary, even inside a part,
/// completes with [BadRequestHttpException]. An [HttpException] its source
/// throws is handed on as it is: the body limit's
/// [PayloadTooLargeHttpException], and what the body of a [Request] throws
/// when its client went away ([ClientDisconnectedException]) or its
/// framing cannot be parsed.
Future<MultipartBody> parseMultipart(
  Stream<List<int>> body,
  String boundary, {
  MultipartLimits limits = const MultipartLimits(),
  Directory? tempDirectory,
}) {
  final result = Completer<MultipartBody>();
  final files = <UploadedFile>[];
  _Parts? parts;
  // package:mime throws some parse errors synchronously inside its stream
  // listener, where they escape as uncaught zone errors instead of stream
  // errors; the guarded zone turns them into a 400 instead of a hang.
  runZonedGuarded(
    () async {
      try {
        final reader = parts = _Parts(
          // `bind` (not `transform`) also accepts a `Stream<Uint8List>`.
          MimeMultipartTransformer(boundary)
              .bind(limitPartHeaders(body, boundary, limits, cutsAtEnd: true)),
        );
        result.complete(await _parse(reader, limits, tempDirectory, files));
      } catch (error, stack) {
        if (!result.isCompleted) {
          result.completeError(error, stack);
        }
      }
    },
    (error, stack) {
      final reader = parts;
      if (reader != null) {
        // The parse stops at the part it reads and cleans up.
        reader.fail(error, stack);
        return;
      }
      if (result.isCompleted) {
        return;
      }
      unawaited(_deleteAll(files));
      result.completeError(_bodyError(error), stack);
    },
  );
  return result.future;
}

/// [body] unchanged, failing with [BadRequestHttpException] as soon as a
/// part's header block (from its delimiter line to the blank line ending
/// its headers) holds more than [MultipartLimits.maxPartHeaderBytes] bytes
/// or [MultipartLimits.maxPartHeaders] header lines.
///
/// `package:mime` buffers a part's headers without a limit, up to the
/// body limit (50 MiB by default); this bounds them before it reads them.
/// The bytes are scanned once, in time linear in the body: the delimiter
/// is found with Knuth–Morris–Pratt, so a delimiter split across chunks is
/// found as one that is not.
///
/// Only a delimiter after CRLF is recognised, as RFC 2046 writes it. A
/// body that puts one elsewhere (right after a part's blank line, with no
/// CRLF before it) escapes the limits for the parts after it, and is
/// parsed by `package:mime` as before: the limits fail open there, the
/// parsing does not change. A body that ends or fails inside a part,
/// which leaves `package:mime`'s part pending, is failed by [_Parts]
/// (`multipart_test.dart` and `multipart_socket_test.dart`, #145).
///
/// With [cutsAtEnd] the body handed on ends with its closing delimiter and
/// one CRLF, whatever came after it. That CRLF may be missing and text may
/// follow it (RFC 2046 §5.1.1), but `package:mime` fails without the one,
/// and with the other it can leave the body paused for ever.
@visibleForTesting
Stream<List<int>> limitPartHeaders(
  Stream<List<int>> body,
  String boundary,
  MultipartLimits limits, {
  bool cutsAtEnd = false,
}) async* {
  final scanner = PartHeaderScanner(
    boundary,
    maxBytes: limits.maxPartHeaderBytes,
    maxHeaders: limits.maxPartHeaders,
  );
  await for (final chunk in body) {
    if (cutsAtEnd && scanner.isAtEnd) {
      continue; // Read, so that the body ends, and ignored.
    }
    final end = scanner.add(chunk);
    if (cutsAtEnd && scanner.isAtEnd) {
      yield chunk.sublist(0, end);
      yield const [0x0d, 0x0a];
    } else {
      yield chunk;
    }
  }
}

/// Follows a multipart body byte by byte and throws
/// [BadRequestHttpException] when a part's header block is too large; see
/// [limitPartHeaders].
@visibleForTesting
final class PartHeaderScanner {
  /// A scanner for the body delimited by [boundary].
  PartHeaderScanner(
    String boundary, {
    required this.maxBytes,
    required this.maxHeaders,
  }) : _delimiter = latin1.encode('\r\n--$boundary') {
    _failure = List<int>.filled(_delimiter.length, 0);
    for (var i = 1, k = 0; i < _delimiter.length; i++) {
      while (k > 0 && _delimiter[i] != _delimiter[k]) {
        k = _failure[k - 1];
      }
      if (_delimiter[i] == _delimiter[k]) {
        k++;
      }
      _failure[i] = k;
    }
  }

  /// The most bytes of one part's header block.
  final int maxBytes;

  /// The most header lines of one part.
  final int maxHeaders;

  final Uint8List _delimiter;
  late final List<int> _failure;

  // The body starts with `--boundary`, without the CRLF before it: the
  // match starts as if that CRLF had been read.
  int _matched = 2;
  _ScanState _state = _ScanState.data;
  int _headerBytes = 0;
  int _headers = 0;
  int _lineBytes = 0;

  /// Whether the last byte of a header block was a CR. Only a LF after one
  /// ends a line; for `package:mime` any other LF is a byte of the header.
  bool _afterCr = false;
  int _dashes = 0;

  /// Whether the closing delimiter has been read.
  bool get isAtEnd => _state == _ScanState.epilogue;

  /// Reads [chunk]; throws when a header block goes past a limit. Returns
  /// how much of [chunk] there is up to the closing delimiter, that
  /// included, or all of it.
  int add(List<int> chunk) {
    final n = chunk.length;
    var i = 0;
    while (i < n) {
      if (_state == _ScanState.data && _matched == 0) {
        // Nothing matched: a delimiter can only start at a CR. Skipping
        // to it in a tight loop keeps the content's bytes cheap; each
        // byte is still read once.
        while (i < n && chunk[i] != 0x0d) {
          i++;
        }
        if (i == n) {
          return n;
        }
      }
      final byte = chunk[i++];
      switch (_state) {
        case _ScanState.data:
          while (_matched > 0 && byte != _delimiter[_matched]) {
            _matched = _failure[_matched - 1];
          }
          if (byte == _delimiter[_matched]) {
            _matched++;
          }
          if (_matched == _delimiter.length) {
            _matched = 0;
            _state = _ScanState.delimiterLine;
            _headerBytes = 0;
            _headers = 0;
            _dashes = 0;
          }
        case _ScanState.delimiterLine:
          _count();
          if (_dashes >= 0 && byte == 0x2d) {
            // `--` right after the boundary closes the body.
            if (++_dashes == 2) {
              _state = _ScanState.epilogue;
              return i;
            }
          } else {
            _dashes = -1;
            if (byte == 0x0a) {
              _state = _ScanState.headers;
              _lineBytes = 0;
              _afterCr = false;
            }
          }
        case _ScanState.headers:
          _count();
          final endsLine = _afterCr && byte == 0x0a;
          _afterCr = byte == 0x0d;
          if (endsLine) {
            if (_lineBytes == 0) {
              // The blank line: the part's content starts.
              _state = _ScanState.data;
              _matched = 0;
            } else if (++_headers > maxHeaders) {
              throw BadRequestHttpException(
                'Malformed multipart body: a part has more than $maxHeaders '
                'headers.',
              );
            }
            _lineBytes = 0;
          } else if (byte != 0x0d) {
            _lineBytes++;
          }
        case _ScanState.epilogue:
          // What follows the closing delimiter is ignored, as by
          // package:mime.
          return n;
      }
    }
    return n;
  }

  void _count() {
    if (++_headerBytes > maxBytes) {
      throw BadRequestHttpException(
        'Malformed multipart body: a part header holds more than $maxBytes '
        'bytes.',
      );
    }
  }
}

enum _ScanState { data, delimiterLine, headers, epilogue }

/// A failure of the body or of its parsing as the client is told it.
Object _bodyError(Object error) => switch (error) {
  MimeMultipartException(:final message) => BadRequestHttpException(
    'Malformed multipart body: $message',
  ),
  // What package:mime throws for the name or the value of a part's header.
  FormatException() => const BadRequestHttpException(
    'Malformed multipart body: a part header is not UTF-8.',
  ),
  // The source dropped or failed while the body arrived. The body of a
  // [Request] reports that as an [HttpException] of its own, handed on
  // below; this is for a stream that comes from elsewhere.
  IOException() => const BadRequestHttpException(
    'Unexpected end of multipart body.',
  ),
  _ => error,
};

/// The parts of a multipart body, read one after the other.
///
/// `package:mime` reports the end or the failure of the body only on the
/// stream of parts, never on the part being read: a body cut off inside a
/// part left that part, and the parse waiting for it, pending for ever
/// (#145). The stream of parts is therefore listened to while a part is
/// read, so such an error fails that part at once. Between parts it is
/// paused, which pauses the body as `await for` did.
final class _Parts {
  _Parts(Stream<MimeMultipart> parts) {
    _subscription = parts.listen(_add, onError: fail, onDone: _end);
  }

  late final StreamSubscription<MimeMultipart> _subscription;
  final List<MimeMultipart> _ready = <MimeMultipart>[];
  bool _ended = false;
  bool _paused = false;
  Object? _error;
  StackTrace? _errorStack;
  Completer<void>? _changed;
  void Function()? _abortRead;

  void _add(MimeMultipart part) {
    _ready.add(part);
    _wake();
  }

  void _end() {
    _ended = true;
    _wake();
  }

  /// Fails the parse with [error]: the part being read at once, the next
  /// call otherwise. The first error wins.
  void fail(Object error, StackTrace stack) {
    if (_error != null) {
      return;
    }
    _error = _bodyError(error);
    _errorStack = stack;
    _wake();
    _abortRead?.call();
  }

  void _wake() {
    final changed = _changed;
    _changed = null;
    changed?.complete();
  }

  void _pause() {
    if (!_paused) {
      _paused = true;
      _subscription.pause();
    }
  }

  void _resume() {
    if (_paused) {
      _paused = false;
      _subscription.resume();
    }
  }

  /// The next part, or `null` after the last one.
  Future<MimeMultipart?> next() async {
    _resume();
    while (true) {
      final error = _error;
      if (error != null) {
        Error.throwWithStackTrace(error, _errorStack!);
      }
      if (_ready.isNotEmpty) {
        return _ready.removeAt(0);
      }
      if (_ended) {
        return null;
      }
      await (_changed ??= Completer<void>()).future;
    }
  }

  /// Passes every chunk of [part] to [onChunk] until the part ends; fails
  /// with what [onChunk] throws or with the body's failure. No more of the
  /// body is read while a future that [onChunk] gives is not done.
  Future<void> read(
    MimeMultipart part,
    FutureOr<void> Function(List<int>) onChunk,
  ) {
    final done = Completer<void>();
    late final StreamSubscription<List<int>> subscription;
    void finish([Object? error, StackTrace? stack]) {
      if (done.isCompleted) {
        return;
      }
      _abortRead = null;
      // Synchronously, while package:mime closes the part: it then pauses
      // the body until the next part is asked for.
      _pause();
      if (error == null) {
        done.complete();
      } else {
        unawaited(subscription.cancel());
        done.completeError(error, stack);
      }
    }

    subscription = part.listen(
      (chunk) {
        try {
          final busy = onChunk(chunk);
          if (busy is Future<void>) {
            subscription.pause(busy.then((_) {}, onError: finish));
          }
        } catch (error, stack) {
          finish(error, stack);
        }
      },
      onError: (Object error, StackTrace stack) =>
          finish(_bodyError(error), stack),
      onDone: finish,
    );
    _abortRead = () => finish(_error, _errorStack);
    _resume();
    if (_error != null) {
      finish(_error, _errorStack);
    }
    return done.future;
  }

  /// Stops reading the body.
  void cancel() {
    _abortRead = null;
    unawaited(_subscription.cancel());
  }
}

void _ignore(List<int> chunk) {}

Future<MultipartBody> _parse(
  _Parts parts,
  MultipartLimits limits,
  Directory? tempDirectory,
  List<UploadedFile> files,
) async {
  final pairs = <(String, Object)>[];
  var count = 0;
  try {
    while (true) {
      final part = await parts.next();
      if (part == null) {
        break;
      }
      if (++count > limits.maxParts) {
        throw const BadRequestHttpException('Too many form fields.');
      }
      final (:name, :filename) = _parseDisposition(
        part.headers['content-disposition'],
      );
      if (name == null || name.isEmpty) {
        await parts.read(part, _ignore);
        continue;
      }
      if (filename == null) {
        pairs.add((name, await _readField(parts, part, limits.maxFieldBytes)));
        continue;
      }
      if (filename.isEmpty) {
        // A file input left empty (PHP's UPLOAD_ERR_NO_FILE): no value.
        await parts.read(part, _ignore);
        continue;
      }
      if (files.length >= limits.maxFiles) {
        throw const BadRequestHttpException('Too many uploaded files.');
      }
      final file = await _writeFile(
        parts,
        part,
        tempDirectory ?? Directory.systemTemp.createTempSync(_ownDirectory),
        clientName: _baseName(filename),
        clientMimeType:
            part.headers['content-type'] ?? 'application/octet-stream',
      );
      files.add(file);
      pairs.add((name, file));
    }
  } catch (_) {
    parts.cancel();
    await _deleteAll(files);
    rethrow;
  }
  return MultipartBody(buildInput(pairs), files);
}

/// How the name of the directory begins that an upload is written to. Each
/// has its own, whatever other servers of the machine do: on POSIX nobody but
/// the user of this process can enter one that is made so (`mkdtemp`).
const String _ownDirectory = 'daravel-upload-';

/// Deletes the uploads that servers which were killed left behind, with
/// their directories: the files with a name of [_tempName] that nobody has
/// written to for a day. A younger one may be in use by another server of the
/// machine; and whatever has another name is not ours. Never fails: what
/// cannot be deleted stays.
@internal
Future<void> sweepUploads() async {
  final before = DateTime.now().subtract(const Duration(days: 1));
  final temporary = Directory.systemTemp;
  try {
    await for (final entry in listDirectory(temporary, followLinks: false)) {
      final name = p.basename(entry.path);
      if (entry is Directory && name.startsWith(_ownDirectory)) {
        final empty = (await entry.stat()).modified.isBefore(before);
        if (await _sweep(entry, before) || empty) {
          await _deleteIfEmpty(entry);
        }
      } else if (entry is Directory && name == 'daravel-uploads') {
        // Until 1.34 every server of the machine wrote to this one.
        await _sweep(entry, before);
      }
    }
  } on FileSystemException {
    // No temporary directory, or none that can be read.
  }
}

/// Whether there was an upload in [directory] from before [before]: it is
/// deleted.
Future<bool> _sweep(Directory directory, DateTime before) async {
  var found = false;
  try {
    await for (final entry in listDirectory(directory, followLinks: false)) {
      if (entry is! File || !_ownName.hasMatch(p.basename(entry.path))) {
        continue;
      }
      try {
        if ((await entry.lastModified()).isBefore(before)) {
          await entry.delete();
          found = true;
        }
      } on FileSystemException {
        // Another server took it first.
      }
    }
  } on FileSystemException {
    // Another user's, or gone meanwhile.
  }
  return found;
}

Future<void> _deleteIfEmpty(Directory directory) async {
  try {
    await directory.delete();
  } on FileSystemException {
    // The application left something in it, or it is gone.
  }
}

/// The directory of the upload at [path], if it is one of [_ownDirectory].
Future<void> _deleteDirectoryOf(String? path) async {
  final directory = path == null ? '' : p.dirname(path);
  if (p.basename(directory).startsWith(_ownDirectory)) {
    await _deleteIfEmpty(Directory(directory));
  }
}

Future<String> _readField(_Parts parts, MimeMultipart part, int limit) async {
  final value = BodyChunks();
  await parts.read(part, (chunk) {
    value.add(chunk);
    if (value.length > limit) {
      throw const PayloadTooLargeHttpException();
    }
  });
  return utf8.decode(value.take(), allowMalformed: true);
}

/// How many bytes of an upload may wait in memory for the disk.
const int _mostUnwritten = 1024 * 1024;

/// How many bytes of an upload are written at once, at least. Each write is a
/// trip to the disk, however little it takes along, and the body may come in
/// pieces of any size.
const int _leastWritten = 16 * 1024;

/// Streams [part] to a temporary file; the file is deleted when the part
/// or the write fails.
Future<UploadedFile> _writeFile(
  _Parts parts,
  MimeMultipart part,
  Directory directory, {
  required String clientName,
  required String clientMimeType,
}) async {
  final path = '${directory.path}/${_tempName()}';
  // A file that cannot be opened or written is thrown by close, below. Left
  // alone it is an error of the zone, which stands for a body that broke off:
  // the client got a 400. `openWrite` opens at once, but whether that failed
  // is heard only by what is written: so it is called for that, not before.
  late final sink = File(path).openWrite()..done.ignore();
  final header = BytesBuilder();
  var size = 0;
  // What is written next, once there is enough of it.
  final next = BodyChunks();
  // What the disk has not taken yet is held in memory: a body that comes
  // faster waits for it.
  var unwritten = 0;
  Future<void>? writing;
  Object? failure;
  StackTrace? failureStack;
  try {
    await parts.read(part, (chunk) {
      next.add(chunk);
      if (next.length >= _leastWritten) {
        sink.add(next.take());
      }
      size += chunk.length;
      if (header.length < UploadedFile.headerLength) {
        final room = UploadedFile.headerLength - header.length;
        header.add(chunk.length <= room ? chunk : chunk.sublist(0, room));
      }
      unwritten += chunk.length;
      if (unwritten < _mostUnwritten) {
        return null;
      }
      unwritten = 0;
      // Once a write has failed `flush` never ends, and only `done` tells.
      return writing = Future.any<void>([sink.flush(), sink.done]);
    });
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
  }
  try {
    // The part may have failed meanwhile, and a sink that is being flushed
    // cannot be closed.
    await writing;
    if (failure == null && next.isNotEmpty) {
      sink.add(next.take());
    }
  } catch (error, stack) {
    failure ??= error;
    failureStack ??= stack;
  }
  try {
    await sink.close();
  } catch (error, stack) {
    failure ??= error;
    failureStack ??= stack;
  }
  if (failure != null) {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Never created, or already gone.
    }
    await _deleteDirectoryOf(path);
    Error.throwWithStackTrace(failure, failureStack!);
  }
  return UploadedFile.temporary(
    path: path,
    clientName: clientName,
    clientMimeType: clientMimeType.split(';').first.trim(),
    size: size,
    header: header.takeBytes(),
  );
}

/// After a failed parse, whose own error is the one to report.
Future<void> _deleteAll(List<UploadedFile> files) async {
  try {
    await deleteUploadedFiles(files);
  } on FileSystemException {
    // Every other file is deleted all the same.
  }
}

/// Deletes the temporary file of each of [files] and its directory. One that
/// cannot be deleted does not keep the others: the first such error is thrown
/// once all were tried.
@internal
Future<void> deleteUploadedFiles(List<UploadedFile> files) async {
  (Object, StackTrace)? failure;
  for (final file in files) {
    try {
      await file.delete();
      await _deleteDirectoryOf(file.path);
    } on FileSystemException catch (error, stack) {
      failure ??= (error, stack);
    }
  }
  if (failure case (final error, final stack)) {
    Error.throwWithStackTrace(error, stack);
  }
}

/// `form-data; name="a"; filename="b.png"` → `(name: a, filename: b.png)`,
/// an RFC 5987 `filename*=UTF-8''...` before the plain one. Of a parameter
/// that comes twice the last counts. The others are not kept: a client may
/// write thousands, with names that collide in a map.
({String? name, String? filename}) _parseDisposition(String? header) {
  String? name, filename, extended;
  if (header == null) {
    return (name: name, filename: filename);
  }
  for (final (key, value) in dispositionParameters(header)) {
    switch (key.toLowerCase()) {
      case 'name':
        name = value;
      case 'filename':
        filename = value;
      case 'filename*':
        final quote = value.indexOf("''");
        try {
          extended = quote == -1
              ? value
              : Uri.decodeComponent(value.substring(quote + 2));
        } on ArgumentError {
          // Not percent-encoded: the parameter is left out.
        } on FormatException {
          // Bytes that are not UTF-8: likewise.
        }
    }
  }
  return (name: name, filename: extended ?? filename);
}

/// The `key=value` parameters of a `Content-Disposition` header, values
/// unquoted and unescaped: what the regular expression
/// `([A-Za-z*]+)\s*=\s*(?:"((?:\\.|[^"\\])*)"|([^;]*))` found, in one pass.
/// A backslash escapes a quote and a backslash, as in PHP; before anything
/// else it is itself, for no client escapes those of `C:\tmp\a.png`.
/// That expression retried every position of a long run of letters without
/// `=` (a client's part header), quadratic: 64 000 letters took 79 s. A
/// quoted value without its closing quote is taken unquoted, as the
/// expression's second branch did.
@visibleForTesting
Iterable<(String, String)> dispositionParameters(String header) sync* {
  bool isKey(int c) =>
      (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || c == 0x2a;
  bool isSpace(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0d);
  bool isLineEnd(int c) => c == 0x0a || c == 0x0d || c == 0x2028 || c == 0x2029;
  final n = header.length;
  var i = 0;
  while (i < n) {
    if (!isKey(header.codeUnitAt(i))) {
      i++;
      continue;
    }
    final keyStart = i;
    while (i < n && isKey(header.codeUnitAt(i))) {
      i++;
    }
    final key = header.substring(keyStart, i);
    var j = i;
    while (j < n && isSpace(header.codeUnitAt(j))) {
      j++;
    }
    if (j >= n || header.codeUnitAt(j) != 0x3d) {
      // No `=` after this key: a match cannot start inside it either, as
      // the same text follows; go on after it.
      continue;
    }
    j++;
    while (j < n && isSpace(header.codeUnitAt(j))) {
      j++;
    }
    if (j < n && header.codeUnitAt(j) == 0x22) {
      final value = StringBuffer();
      var k = j + 1;
      var closed = false;
      while (k < n) {
        final c = header.codeUnitAt(k);
        if (c == 0x22) {
          closed = true;
          k++;
          break;
        }
        if (c == 0x5c) {
          if (k + 1 >= n || isLineEnd(header.codeUnitAt(k + 1))) {
            break;
          }
          final next = header.codeUnitAt(k + 1);
          if (next == 0x22 || next == 0x5c) {
            value.writeCharCode(next);
            k += 2;
            continue;
          }
        }
        value.writeCharCode(c);
        k++;
      }
      if (closed) {
        yield (key, value.toString());
        i = k;
        continue;
      }
    }
    var k = j;
    while (k < n && header.codeUnitAt(k) != 0x3b) {
      k++;
    }
    yield (key, header.substring(j, k).trim());
    i = k;
  }
}

/// The last path segment of a client file name (browsers on Windows may
/// send `C:\fakepath\name.png`).
String _baseName(String name) {
  final segments = name.split(RegExp(r'[\\/]'));
  return segments.last;
}

final Random _random = Random.secure();

String _tempName() =>
    'upload-${DateTime.now().microsecondsSinceEpoch}-'
    '${_random.nextInt(1 << 32).toRadixString(16)}';

/// The names that [_tempName] gives.
final RegExp _ownName = RegExp(r'^upload-[0-9]{16}-[0-9a-f]{1,8}$');
