import 'package:daravel/daravel.dart';

import 'config.dart';
import 'disk.dart';

/// `withS3()` on the application builder.
extension S3ApplicationBuilder on ApplicationBuilder {
  /// Adds the disk [disk] (default `s3`) from `AWS_*` in `.env`, so
  /// `Storage.disk('s3')` (or every `Storage` call, with
  /// `FILESYSTEM_DISK=s3`) reads and writes the bucket.
  ApplicationBuilder withS3({String disk = 's3'}) {
    // By application: one builder can create several.
    final opened = Expando<List<S3Disk>>();
    return withConfig<S3Config>(S3Config.fromEnv)
        .withConfigCheck(
          (env, config) => S3Config.check(env, config, disk: disk),
        )
        .withBindings(
          (container) => container.extend<StorageManager>(
            (manager, c) => manager
              ..extend(disk, () {
                final s3 = S3Disk.fromConfig(
                  disk,
                  c.make<ConfigRepository>().section<S3Config>(),
                );
                (opened[container] ??= []).add(s3);
                return s3;
              }),
          ),
        )
        .withShutdown((container) async {
          for (final s3 in opened[container] ?? const <S3Disk>[]) {
            s3.client.close();
          }
          opened[container] = null;
        }, phase: ShutdownPhase.close);
  }
}

/// Presigned URLs on any [Disk], as Laravel's `Storage::disk('s3')`
/// offers them. A [TemporaryUrlDisk] or [TemporaryUploadDisk] answers
/// them: an [S3Disk] signs them, a `Storage.fake()` disk returns a
/// placeholder URL so code that hands them out can be tested; any other
/// disk throws [StorageException].
extension S3TemporaryUrls on Disk {
  /// See [S3Disk.temporaryUrl].
  String temporaryUrl(
    String path, {
    required DateTime expiration,
    String? responseContentType,
    String? responseContentDisposition,
  }) => switch (this) {
    final TemporaryUrlDisk disk => disk.temporaryUrl(
      path,
      expiration: expiration,
      responseContentType: responseContentType,
      responseContentDisposition: responseContentDisposition,
    ),
    _ => throw StorageException(
      'Disk [$name] does not support temporary URLs.',
    ),
  };

  /// See [S3Disk.temporaryUploadUrl].
  S3PresignedRequest temporaryUploadUrl(
    String path, {
    required DateTime expiration,
    String? contentType,
    int? contentLength,
  }) => switch (this) {
    final TemporaryUploadDisk disk => disk.temporaryUploadUrl(
      path,
      expiration: expiration,
      contentType: contentType,
      contentLength: contentLength,
    ),
    _ => throw StorageException(
      'Disk [$name] does not support temporary upload URLs.',
    ),
  };

  /// See [S3Disk.temporaryUploadForm].
  S3PresignedPost temporaryUploadForm(
    String path, {
    required DateTime expiration,
    int? maxSize,
    int minSize = 0,
    String? contentType,
    String? contentTypePrefix,
    String? visibility,
  }) => switch (this) {
    final TemporaryUploadDisk disk => disk.temporaryUploadForm(
      path,
      expiration: expiration,
      maxSize: maxSize,
      minSize: minSize,
      contentType: contentType,
      contentTypePrefix: contentTypePrefix,
      visibility: visibility,
    ),
    _ => throw StorageException(
      'Disk [$name] does not support temporary upload forms.',
    ),
  };
}
