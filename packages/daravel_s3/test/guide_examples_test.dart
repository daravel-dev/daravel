// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/s3.md by `dart run tool/docs/generate.dart`: they compile
// and run here against the in-memory S3 server of test/support, so the guide
// never shows code that does not work.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/fake_s3.dart';
import 'support/post_form.dart';

/// The guide's tour of the disk; returns what it read back and listed.
Future<({Uint8List png, List<String> files})> useTheDisk(
  int userId,
  List<int> bytes,
) async {
  // #region s3-disk
  await Storage.disk('s3').put('avatars/$userId.png', bytes);
  final png = await Storage.disk('s3').getBytes('avatars/$userId.png');

  // Copied inside S3: the bytes do not pass through the server.
  await Storage.disk('s3').copy('a.pdf', 'archive/a.pdf');
  // Asks for each path whether it is there, then one request per 1000.
  await Storage.disk('s3').delete(['old/1.txt', 'old/2.txt']);
  final files = await Storage.disk('s3').allFiles('reports');
  // #endregion s3-disk
  return (png: png, files: files);
}

// #region s3-recordings
// routes/api.dart
void recordingRoutes(Router router) {
  router.post('/recordings', (request) async {
    final data = await request.validate({'video': Rules.required().file()});
    final path = await data.file('video').store('recordings', disk: 's3');
    return {'path': path};
  });
}
// #endregion s3-recordings

void downloadRoutes(Router router) {
  router.get('/recordings/{id}', (request) {
    final id = request.param<String>('id');
    // #region s3-stream
    return Response.stream(
      Storage.disk('s3').readStream('recordings/$id.mp4'),
      contentType: 'video/mp4',
    );
    // #endregion s3-stream
  });
}

/// The guide's download link for invoice 1029.
String invoiceLink() {
  // #region s3-temporary-url
  final url = Storage.disk('s3').temporaryUrl(
    'invoices/1029.pdf',
    expiration: 30.minutes.fromNow,
    responseContentDisposition: 'attachment; filename="invoice-1029.pdf"',
  );
  // #endregion s3-temporary-url
  return url;
}

// #region s3-upload-url
// routes/api.dart
void directUploadRoutes(Router router) {
  router.post('/uploads', (_) {
    final path = 'materials/${Str.uuid()}.mp4';
    final upload = Storage.disk('s3').temporaryUploadUrl(
      path,
      expiration: 15.minutes.fromNow,
      contentType: 'video/mp4',
    );
    return {'path': path, ...upload.toJson()}; // method, url, headers
  });
}
// #endregion s3-upload-url

// #region s3-upload-form
// routes/api.dart
void formUploadRoutes(Router router) {
  router.post('/uploads', (_) {
    final path = 'materials/${Str.uuid()}.mp4';
    final form = Storage.disk('s3').temporaryUploadForm(
      path,
      expiration: 15.minutes.fromNow,
      maxSize: 500 * 1024 * 1024, // 500 MB
      contentTypePrefix: 'video/', // or contentType: 'video/mp4', exactly
    );
    return {'path': path, ...form.toJson()}; // method, url, fields
  });
}
// #endregion s3-upload-form

/// The README's tour; returns the presigned download and upload.
Future<(String, S3PresignedRequest)> readmeTour(
  List<int> bytes,
  UploadedFile video,
) async {
  // #region readme-s3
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
  // #endregion readme-s3
  return (url, upload);
}

void main() {
  late FakeS3 s3;
  late Application app;
  late TestClient client;

  Future<void> boot(void Function(Router router) routes) async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'AWS_ACCESS_KEY_ID': s3.signer.accessKey,
          'AWS_SECRET_ACCESS_KEY': s3.signer.secretKey,
          'AWS_DEFAULT_REGION': s3.signer.region,
          'AWS_BUCKET': s3.bucket,
          'AWS_ENDPOINT': s3.endpoint,
          'AWS_USE_PATH_STYLE_ENDPOINT': 'true',
        })
        .withLogLevel(LogLevel.critical)
        .withS3()
        .withRouting(api: routes)
        .create();
    await app.boot();
    client = TestClient(app);
  }

  setUp(() async => s3 = await FakeS3.start());
  tearDown(() async {
    await app.shutdown();
    await s3.close();
  });

  test('the disk puts, reads, copies server side, deletes in one request '
      'and lists the bucket', () async {
    await boot(recordingRoutes);
    await app.run(() async {
      final disk = Storage.disk('s3');
      await disk.put('a.pdf', 'pdf');
      await disk.put('old/1.txt', '1');
      await disk.put('old/2.txt', '2');
      await disk.put('reports/2026/q1.csv', 'q1');
      await disk.put('reports/q2.csv', 'q2');
      s3.log.clear();

      final (:png, :files) = await useTheDisk(7, [137, 80, 78, 71]);
      expect(png, [137, 80, 78, 71]);
      expect(s3.objects['avatars/7.png']?.type, 'image/png');
      expect(s3.objects['archive/a.pdf']?.bytes, utf8.encode('pdf'));
      // The copy is one PUT with a copy source, no GET of a.pdf.
      expect(s3.log, isNot(contains('GET /bucket/a.pdf')));
      expect(s3.log.where((line) => line.startsWith('POST')), [
        'POST /bucket?delete=',
      ]);
      expect(s3.objects.keys, isNot(contains('old/1.txt')));
      expect(s3.objects.keys, isNot(contains('old/2.txt')));
      expect(files, unorderedEquals(['reports/2026/q1.csv', 'reports/q2.csv']));
    });
  });

  test('an uploaded video is stored on the bucket, a request without one '
      'answers 422, and the download streams it back', () async {
    await boot((router) {
      recordingRoutes(router);
      downloadRoutes(router);
    });
    final video = Uint8List.fromList(List.generate(4096, (i) => i % 251));

    final stored = await client.post(
      '/api/recordings',
      files: {'video': UploadedFile.fromBytes(video, name: 'talk.mp4')},
    );
    stored.assertOk();
    final path = stored.jsonMap['path'].toString();
    expect(path, startsWith('recordings/'));
    expect(s3.objects[path]?.bytes, video);
    // One part: a single PUT, no multipart upload.
    expect(s3.log.where((line) => line.contains('uploads')), isEmpty);

    for (final body in [
      <String, Object?>{},
      {'video': 'not a file'},
    ]) {
      (await client.post(
        '/api/recordings',
        json: body,
      )).assertUnprocessable().assertJsonValidationErrors(['video']);
    }

    await app.run(() => Storage.disk('s3').put('recordings/42.mp4', video));
    final download = await client.get('/api/recordings/42');
    download
      ..assertOk()
      ..assertHeader('content-type', 'video/mp4');
    expect(download.bodyBytes, video);
  });

  test('a temporary URL downloads the private object, '
      "and its expiry follows Daravel's clock", () async {
    await boot(recordingRoutes);
    await app.run(() async {
      await Storage.disk('s3').put('invoices/1029.pdf', 'invoice 1029');

      final url = invoiceLink();
      final query = Uri.parse(url).queryParameters;
      expect(
        query['response-content-disposition'],
        'attachment; filename="invoice-1029.pdf"',
      );
      final download = await _send('GET', url);
      expect(download.status, 200, reason: download.body);
      expect(download.body, 'invoice 1029');
      // Another object is not covered by the signature.
      final other = url.replaceFirst('1029.pdf', '1030.pdf');
      expect((await _send('GET', other)).status, 403);

      Clock.fake(DateTime.utc(2030, 1, 2, 3, 4, 5));
      addTearDown(Clock.restore);
      final frozen = Uri.parse(invoiceLink()).queryParameters;
      expect(frozen['X-Amz-Date'], '20300102T030405Z');
      expect(frozen['X-Amz-Expires'], '1800');
    });
  });

  test('a direct upload URL takes the file with the returned headers, '
      'and refuses another content type', () async {
    await boot(directUploadRoutes);
    final response = await client.post('/api/uploads');
    response
      ..assertOk()
      ..assertJsonPath('method', 'PUT')
      ..assertJsonPath('headers', {'content-type': 'video/mp4'});
    final path = response.jsonMap['path'].toString();
    expect(path, matches(RegExp(r'^materials/[0-9a-f-]{36}\.mp4$')));
    final url = response.jsonMap['url'].toString();

    final wrongType = await _send(
      'PUT',
      url,
      headers: {'content-type': 'text/html'},
      body: 'x',
    );
    expect(wrongType.status, 403);

    final upload = await _send(
      'PUT',
      url,
      headers: {'content-type': 'video/mp4'},
      body: 'movie bytes',
    );
    expect(upload.status, 200, reason: upload.body);
    expect(s3.objects[path]?.bytes, utf8.encode('movie bytes'));
  });

  test('a POST form takes a video under the size cap and refuses another '
      'content type or a changed field', () async {
    await boot(formUploadRoutes);
    final response = await client.post('/api/uploads');
    response
      ..assertOk()
      ..assertJsonPath('method', 'POST');
    final path = response.jsonMap['path'].toString();
    final url = response.jsonMap['url'].toString();
    final fields = switch (response.jsonMap['fields']) {
      final Map<String, Object?> map => {
        for (final MapEntry(:key, :value) in map.entries) key: value.toString(),
      },
      final other => fail('fields is not a map: $other'),
    };
    expect(fields['key'], path);
    // The size cap is in the signed policy.
    final policy = utf8.decode(base64.decode(fields['policy'] ?? ''));
    expect(policy, contains('["content-length-range",0,524288000]'));

    for (final tampered in [
      {...fields, 'Content-Type': 'text/html'},
      {...fields, 'key': 'materials/other.mp4', 'Content-Type': 'video/mp4'},
    ]) {
      final refused = await postForm(url, tampered, [1, 2, 3]);
      expect(refused.status, 403, reason: '$tampered');
    }
    expect(s3.objects, isEmpty);

    final stored = await postForm(
      url,
      {...fields, 'Content-Type': 'video/mp4'},
      [1, 2, 3],
    );
    expect(stored.status, 204, reason: stored.body);
    expect(s3.objects[path]?.type, 'video/mp4');
  });

  test("the README's tour stores, uploads and presigns", () async {
    await boot(recordingRoutes);
    await app.run(() async {
      await Storage.disk('s3').put('invoices/1029.pdf', 'invoice 1029');
      final video = UploadedFile.fromBytes(
        List.filled(1000, 7),
        name: 'talk.mp4',
      );

      final (url, upload) = await readmeTour([1, 2, 3], video);
      expect(s3.objects['avatars/1.png']?.bytes, [1, 2, 3]);
      final stored = [
        for (final key in s3.objects.keys)
          if (key.startsWith('recordings/')) key,
      ];
      expect(stored, hasLength(1));
      expect(s3.objects[stored.single]?.bytes, List.filled(1000, 7));
      expect((await _send('GET', url)).body, 'invoice 1029');
      expect(upload.method, 'PUT');
      expect(upload.headers, {'content-type': 'video/mp4'});
      final put = await _send(
        'PUT',
        upload.url,
        headers: upload.headers,
        body: 'movie',
      );
      expect(put.status, 200, reason: put.body);
      expect(s3.objects['materials/a.mp4']?.bytes, utf8.encode('movie'));
    });
  });

  test('Storage.fake hands out placeholder URLs without a network', () async {
    await boot(directUploadRoutes);
    // #region s3-testing
    final disk = Storage.fake('s3');
    final response = await client.post('/api/uploads');
    response.assertOk();
    final path = response.jsonMap['path'].toString();
    expect(response.jsonMap['url'], startsWith('/storage/s3/$path?'));
    disk.assertMissing(path); // the client uploads it
    // #endregion s3-testing
    expect(s3.log, isEmpty);
  });
}

Future<({int status, String body})> _send(
  String method,
  String url, {
  Map<String, String> headers = const {},
  String body = '',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    headers.forEach(request.headers.set);
    final bytes = utf8.encode(body);
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close();
    return (
      status: response.statusCode,
      body: await utf8.decoder.bind(response).join(),
    );
  } finally {
    client.close(force: true);
  }
}
