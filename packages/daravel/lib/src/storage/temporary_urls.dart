import 'storage.dart';

/// A [Disk] that hands out time-limited download URLs (Laravel's
/// `Storage::temporaryUrl()`): an S3 disk of `package:daravel_s3` signs
/// them, a `Storage.fake()` disk returns a placeholder for tests.
///
/// The local disk does not: Laravel signs local URLs only for a disk that a
/// route of its own serves (`'serve' => true`), and Daravel has no such
/// route yet. Ask a disk with [DiskTemporaryUrlSupport.providesTemporaryUrls]
/// (Laravel's `providesTemporaryUrls()`), or with `is TemporaryUrlDisk`.
abstract interface class TemporaryUrlDisk implements Disk {
  /// A URL that reads [path] until [expiration], without the disk's
  /// credentials. [responseContentType] and [responseContentDisposition]
  /// set the headers the download is answered with, where the disk can
  /// (Laravel's `ResponseContentType` and `ResponseContentDisposition`
  /// options).
  String temporaryUrl(
    String path, {
    required DateTime expiration,
    String? responseContentType,
    String? responseContentDisposition,
  });
}

/// A [Disk] a client can upload to directly, with a presigned request
/// (Laravel's `Storage::temporaryUploadUrl()`) or a presigned form.
abstract interface class TemporaryUploadDisk implements Disk {
  /// A presigned `PUT` of [path] until [expiration]: the client sends the
  /// file with [PresignedRequest.headers] unchanged. [contentType] and
  /// [contentLength], when given, are part of what is signed.
  PresignedRequest temporaryUploadUrl(
    String path, {
    required DateTime expiration,
    String? contentType,
    int? contentLength,
  });

  /// A presigned `POST` form for [path] until [expiration], which can cap
  /// the size: a file over [maxSize] bytes, or under [minSize], is refused
  /// by the store, and so is a content type other than [contentType] or
  /// not starting with [contentTypePrefix]. [visibility] (`public` or
  /// `private`) overrides the disk's for the uploaded file.
  PresignedPost temporaryUploadForm(
    String path, {
    required DateTime expiration,
    int? maxSize,
    int minSize = 0,
    String? contentType,
    String? contentTypePrefix,
    String? visibility,
  });
}

/// Whether a disk provides temporary URLs, as Laravel's
/// `FilesystemAdapter` answers it.
extension DiskTemporaryUrlSupport on Disk {
  /// Whether this disk is a [TemporaryUrlDisk] (Laravel's
  /// `providesTemporaryUrls()`).
  bool get providesTemporaryUrls => this is TemporaryUrlDisk;

  /// Whether this disk is a [TemporaryUploadDisk] (Laravel's
  /// `providesTemporaryUploadUrls()`).
  bool get providesTemporaryUploadUrls => this is TemporaryUploadDisk;
}

/// A presigned request for a client to send itself, such as a browser or
/// Flutter app uploading straight to a bucket (Laravel's
/// `temporaryUploadUrl` array: `url` and `headers`).
final class PresignedRequest {
  /// A presigned request: [method] on [url] with [headers].
  const PresignedRequest(this.method, this.url, this.headers);

  /// The HTTP method.
  final String method;

  /// The presigned URL.
  final String url;

  /// Headers the request must carry unchanged: they are signed.
  final Map<String, String> headers;

  /// The request as JSON, for a browser client.
  Map<String, Object?> toJson() => {
    'method': method,
    'url': url,
    'headers': headers,
  };
}

/// A presigned `POST` form (S3's POST policy) for a browser or app to
/// upload with: send [fields] as `multipart/form-data` to [url], with the
/// file as the last field, named `file`. Unlike a presigned `PUT` the
/// policy can bound the size and the content type.
final class PresignedPost {
  /// A presigned form upload to [url] with [fields].
  const PresignedPost(this.url, this.fields);

  /// The form's action URL.
  final String url;

  /// Form fields to send unchanged, before `file`.
  final Map<String, String> fields;

  /// The upload as JSON, for a browser client.
  Map<String, Object?> toJson() => {
    'method': 'POST',
    'url': url,
    'fields': fields,
  };
}
