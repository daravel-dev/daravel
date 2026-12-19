import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

import 'file_adder.dart';
import 'media_library.dart';

/// A ticket for a client to upload a file straight to a disk (an S3
/// bucket), made by [MediaLibrary.presignUpload]: send [fields] and then
/// the file, named `file`, as `multipart/form-data` to [url]; then hand
/// [token] back to the application, which adds the file with
/// `addMediaFromPresignedUpload(token)`.
final class PresignedMediaUpload {
  /// The upload of [form] to [path] on [disk], claimed with [token] until
  /// [expiresAt].
  PresignedMediaUpload({
    required PresignedPost form,
    required this.token,
    required this.disk,
    required this.path,
    required this.expiresAt,
  }) : url = form.url,
       fields = form.fields;

  /// The form's action URL.
  final String url;

  /// The form's fields, to send unchanged before `file`.
  final Map<String, String> fields;

  /// What the client hands back to add the file: the disk, the staged
  /// path, the file name, the size and the expiry as base64url JSON, then
  /// a dot and an HMAC-SHA256 of it under a key derived from the
  /// application key for this use only. The client can read it, not
  /// change it.
  final String token;

  /// The disk the file goes to.
  final String disk;

  /// Where the file is staged on [disk] until it is added:
  /// `_media_staging/<uuid>/<file name>`.
  final String path;

  /// When the form and the token stop working.
  final DateTime expiresAt;

  /// The ticket for the client: `method`, `url`, `fields`, `token` and
  /// `expires_at`.
  Map<String, Object?> toJson() => {
    'method': 'POST',
    'url': url,
    'fields': fields,
    'token': token,
    'expires_at': expiresAt.toUtc().toIso8601String(),
  };
}

/// The directory of files uploaded with a presigned form and not added
/// yet, at the root of their disk.
const String presignedStagingDirectory = '_media_staging';

/// What a token of [MediaLibrary.presignUpload] holds once it was read and
/// checked. Not exported.
final class UploadClaim {
  UploadClaim._({
    required this.uuid,
    required this.disk,
    required this.path,
    required this.fileName,
    required this.size,
  });

  /// The media's UUID to be.
  final String uuid;

  /// The disk of the upload.
  final String disk;

  /// The staged file on [disk].
  final String path;

  /// The sanitized file name.
  final String fileName;

  /// The most bytes the file may have: the size the upload was made for.
  final int size;
}

const String _purpose = 'daravel_medialibrary.presigned_upload';

/// What the application key is derived with for these tokens: a MAC made
/// with the key for anything else (a `Crypt` payload, a signed URL, a
/// Laravel application sharing the key) is not one of theirs.
const String _keyLabel = 'daravel_medialibrary.presigned_upload.v1';

const Set<String> _fields = {
  'purpose',
  'uuid',
  'disk',
  'path',
  'file_name',
  'size',
  'expires',
};

/// The signing keys: one derived from each key of the encrypter, the
/// application key first, then `APP_PREVIOUS_KEYS`.
List<Hmac> _signers() => [
  for (final key in Crypt.encrypter.keys)
    Hmac(sha256, Hmac(sha256, key).convert(utf8.encode(_keyLabel)).bytes),
];

String _mac(Hmac signer, String body) =>
    base64Url.encode(signer.convert(utf8.encode(body)).bytes);

final RegExp _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

String _stagingPath(String uuid, String fileName) =>
    '$presignedStagingDirectory/$uuid/$fileName';

/// [MediaLibrary.presignUpload]. Not exported.
Future<PresignedMediaUpload> presignMediaUpload({
  required String fileName,
  required int size,
  String? disk,
  Duration expiresIn = const Duration(minutes: 15),
}) async {
  if (size < 0) {
    throw ArgumentError.value(size, 'size', 'Must not be negative.');
  }
  if (expiresIn < const Duration(seconds: 2)) {
    // The form is signed in whole seconds, with at least one left.
    throw ArgumentError.value(
      expiresIn,
      'expiresIn',
      'Must be at least 2 seconds.',
    );
  }
  final config = MediaLibrary.config;
  if (size > config.maxFileSize) {
    throw fileTooBig(size, config.maxFileSize);
  }
  final name = sanitizeFileName(
    fileName,
    disallowed: config.disallowedExtensions,
  );
  final diskName = disk ?? config.diskName;
  final target = Storage.disk(diskName);
  if (target is! TemporaryUploadDisk) {
    throw StorageException(
      'Disk [$diskName] does not support temporary upload forms.',
    );
  }
  final uuid = Str.uuid();
  final path = _stagingPath(uuid, name);
  // Whole seconds, rounded up: the token, and the policy S3 checks, say
  // the same time, never sooner than asked.
  final end = Clock.now().toUtc().add(expiresIn).microsecondsSinceEpoch;
  const second = Duration.microsecondsPerSecond;
  final expiresAt = DateTime.fromMicrosecondsSinceEpoch(
    (end + second - 1) ~/ second * second,
    isUtc: true,
  );
  final form = target.temporaryUploadForm(
    path,
    expiration: expiresAt,
    maxSize: size,
    // Nobody reads it before it was checked, whatever the disk's own.
    visibility: 'private',
  );
  final body = base64Url.encode(
    utf8.encode(
      jsonEncode({
        'purpose': _purpose,
        'uuid': uuid,
        'disk': diskName,
        'path': path,
        'file_name': name,
        'size': size,
        'expires': expiresAt.millisecondsSinceEpoch ~/ 1000,
      }),
    ),
  );
  final token = '$body.${_mac(_signers().first, body)}';
  return PresignedMediaUpload(
    form: form,
    token: token,
    disk: diskName,
    path: path,
    expiresAt: expiresAt,
  );
}

/// Reads [token] of [presignMediaUpload]: [InvalidUploadToken] unless its
/// MAC is that of a key derived from the application key (or one of
/// `APP_PREVIOUS_KEYS`), compared in constant time, and it holds exactly
/// the fields of a presigned upload, which agree, and is not past its
/// expiry by [Clock]. Not exported.
Future<UploadClaim> readUploadToken(String token) async {
  final parts = token.split('.');
  if (parts.length != 2 || parts[0].isEmpty || parts[1].isEmpty) {
    throw InvalidUploadToken.invalid();
  }
  final [body, mac] = parts;
  if (!_signers().any(
    (signer) => constantTimeEquals(_mac(signer, body), mac),
  )) {
    throw InvalidUploadToken.invalid();
  }
  final Object? payload;
  try {
    payload = jsonDecode(utf8.decode(base64Url.decode(body)));
  } on FormatException {
    throw InvalidUploadToken.invalid();
  }
  // No field but these; the pattern below requires each of them.
  if (payload is! Map<String, Object?> ||
      !payload.keys.every(_fields.contains)) {
    throw InvalidUploadToken.invalid();
  }
  if (payload
      case {
        'purpose': _purpose,
        'uuid': final String uuid,
        'disk': final String disk,
        'path': final String path,
        'file_name': final String fileName,
        'size': final int size,
        'expires': final int expires,
      }
      when _uuid.hasMatch(uuid) &&
          size >= 0 &&
          _isSanitized(fileName) &&
          path == _stagingPath(uuid, fileName)) {
    if (Clock.now().millisecondsSinceEpoch > expires * 1000) {
      throw InvalidUploadToken.expired();
    }
    return UploadClaim._(
      uuid: uuid,
      disk: disk,
      path: path,
      fileName: fileName,
      size: size,
    );
  }
  throw InvalidUploadToken.invalid();
}

/// Whether [fileName] is its own sanitized name: one segment, no
/// separator, not `.` or `..`.
bool _isSanitized(String fileName) {
  try {
    return sanitizeFileName(fileName) == fileName;
  } on FileCannotBeAdded {
    return false;
  }
}
