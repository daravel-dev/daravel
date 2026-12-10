<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_s3

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_s3/README.id.md)

A [Daravel](https://pub.dev/packages/daravel) `Storage` disk on AWS S3 and
S3-compatible stores: Cloudflare R2, MinIO, DigitalOcean Spaces, Backblaze
B2, Wasabi and Google Cloud Storage. It reads Laravel's `AWS_*` variables,
so a Laravel and a Daravel application share one `.env` and one bucket.

```bash
dart pub add daravel_s3
```

<!-- include: packages/daravel_s3/test/guide_examples_test.dart#readme-s3 -->
```dart
// .withS3() in bootstrap/app.dart reads AWS_ACCESS_KEY_ID, AWS_BUCKET...
await Storage.disk('s3').put('avatars/1.png', bytes);
// Streamed: at most one 8 MiB part is in memory.
await video.store('recordings', disk: 's3');

final url = Storage.disk('s3')
    .temporaryUrl('invoices/1029.pdf', expiration: 30.minutes.fromNow);
// A URL, and the headers the client must send with it.
final upload = Storage.disk('s3').temporaryUploadUrl(
  'materials/a.mp4',
  expiration: 15.minutes.fromNow,
  contentType: 'video/mp4',
);
```
<!-- /include -->

- AWS Signature Version 4 in pure Dart, checked against AWS's published S3
  examples; no AWS SDK and no native library.
- Every `Disk` method, held to the same contract tests as the core's
  `LocalDisk` and `MemoryDisk`; server-side copy, batched deletes.
- Streams upload in 8 MiB parts and download as they arrive.
- Presigned download and direct upload URLs, and POST forms that cap an
  upload's size and type; all also on `Storage.fake()`.

Documentation: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/s3.md>.

## License and trademarks

MIT. "Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a
trademark of Google LLC; Amazon S3 and AWS are trademarks of Amazon.com,
Inc. or its affiliates; Cloudflare R2 is a trademark of Cloudflare, Inc.
Daravel is an independent project, not affiliated with or endorsed by any
of them.
