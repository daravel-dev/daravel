import 'package:daravel/daravel.dart';

/// The `s3` disk from `.env`, under the names of Laravel's
/// `config/filesystems.php`: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
/// `AWS_DEFAULT_REGION`, `AWS_BUCKET`, `AWS_URL`, `AWS_ENDPOINT` and
/// `AWS_USE_PATH_STYLE_ENDPOINT`, plus `AWS_SESSION_TOKEN` (temporary
/// credentials) and `AWS_VISIBILITY` (`private` or `public`).
final class S3Config implements ConfigSection {
  /// S3 settings; usually from `.env` (`AWS_*`).
  const S3Config({
    this.accessKey = '',
    this.secretKey = '',
    this.region = 'us-east-1',
    this.bucket = '',
    this.url,
    this.endpoint,
    this.usePathStyleEndpoint = false,
    this.sessionToken,
    this.root = '',
    this.visibility = 'private',
  });

  /// The settings in `AWS_*`, as Laravel names them.
  factory S3Config.fromEnv(Env env) {
    // `AWS_ENDPOINT=` is there and says nothing.
    String? given(String key) => switch (env.maybeString(key)?.trim()) {
      null || '' => null,
      final value => value,
    };
    return S3Config(
      accessKey: env.string('AWS_ACCESS_KEY_ID', ''),
      secretKey: env.string('AWS_SECRET_ACCESS_KEY', ''),
      region: given('AWS_DEFAULT_REGION') ?? 'us-east-1',
      bucket: env.string('AWS_BUCKET', ''),
      url: given('AWS_URL'),
      endpoint: given('AWS_ENDPOINT'),
      usePathStyleEndpoint: env.boolean('AWS_USE_PATH_STYLE_ENDPOINT'),
      sessionToken: given('AWS_SESSION_TOKEN'),
      visibility: given('AWS_VISIBILITY') ?? 'private',
    );
  }

  /// `AWS_ACCESS_KEY_ID`.
  final String accessKey;

  /// The secret access key.
  final String secretKey;

  /// The region (`AWS_DEFAULT_REGION`).
  final String region;

  /// The bucket (`AWS_BUCKET`).
  final String bucket;

  /// The public base URL of [S3Disk.url] (a CDN in front of the bucket);
  /// without it URLs point at the bucket itself.
  final String? url;

  /// An S3-compatible endpoint (R2, MinIO, Spaces, GCS); AWS when `null`.
  final String? endpoint;

  /// `endpoint/bucket/key` instead of `bucket.endpoint/key` (MinIO).
  final bool usePathStyleEndpoint;

  /// A temporary session token.
  final String? sessionToken;

  /// A prefix every key of the disk lives under (Laravel's `root`).
  final String root;

  /// `public` sends `x-amz-acl: public-read` with each write.
  final String visibility;

  /// Errors for a default disk [disk], the bucket's, without credentials or a
  /// bucket.
  static Iterable<ConfigIssue> check(
    Env env,
    ConfigRepository config, {
    String disk = 's3',
  }) {
    if (config.section<StorageConfig>().defaultDisk != disk) {
      return const [];
    }
    final s3 = config.section<S3Config>();
    return [
      for (final (name, value) in [
        ('AWS_ACCESS_KEY_ID', s3.accessKey),
        ('AWS_SECRET_ACCESS_KEY', s3.secretKey),
        ('AWS_BUCKET', s3.bucket),
      ])
        if (value.isEmpty)
          ConfigIssue(
            ConfigIssueLevel.error,
            'S3: FILESYSTEM_DISK is $disk but $name is empty.',
          ),
      if (s3.visibility != 'private' && s3.visibility != 'public')
        ConfigIssue(
          ConfigIssueLevel.error,
          'S3: AWS_VISIBILITY must be private or public, not '
          '${s3.visibility}.',
        ),
    ];
  }

  @override
  String get key => 's3';

  @override
  Map<String, Object?> toMap() => {
    'driver': 's3',
    'key': accessKey,
    'secret': secretKey.isEmpty ? '' : '********',
    'region': region,
    'bucket': bucket,
    'url': url == null ? null : redactUrl(url!),
    'endpoint': endpoint == null ? null : redactUrl(endpoint!),
    'use_path_style_endpoint': usePathStyleEndpoint,
    'token': sessionToken == null ? null : '********',
    'root': root,
    'visibility': visibility,
  };
}
