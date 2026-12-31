import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

/// The file at [path], outside of the overrides of a test.
File _realFile(String path) => Zone.root.run(() => File(path));

/// A file the system refuses to delete (root may delete any).
final class _Undeletable implements File {
  _Undeletable(this.path);

  @override
  final String path;

  @override
  Future<bool> exists() async => true;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw FileSystemException('Operation not permitted', path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('content type detection (never from the name)', () {
    test('images, documents and text', () {
      final png = UploadedFile.fake.image('a.png');
      expect(png.mimeType, 'image/png');
      expect(png.extension, 'png');
      expect(UploadedFile.fake.image('b.gif').mimeType, 'image/gif');
      expect(
        UploadedFile.fake.withContent('notes.png', 'just text').mimeType,
        'text/plain',
        reason: 'a text file named .png is not an image',
      );
      expect(
        UploadedFile.fake
            .withContent('x.svg', '<?xml version="1.0"?><svg/>')
            .mimeType,
        'image/svg+xml',
      );
      expect(
        UploadedFile.fake.withContent('r.pdf', '%PDF-1.7\n...').extension,
        'pdf',
      );
      final docx = Uint8List.fromList([
        0x50, 0x4B, 0x03, 0x04, // zip
        ...'[Content_Types].xml word/document.xml'.codeUnits,
      ]);
      expect(UploadedFile.fromBytes(docx, name: 'cv.docx').extension, 'docx');
      expect(
        UploadedFile.fake.create('empty.bin').mimeType,
        'application/x-empty',
      );
      expect(
        UploadedFile.fromBytes(const [0, 1, 2, 3, 255], name: 'x.jpg').mimeType,
        'application/octet-stream',
      );
    });

    test('hashName keeps the detected extension', () {
      final name = UploadedFile.fake.image('photo.PNG').hashName('avatars');
      expect(name, matches(RegExp(r'^avatars/[A-Za-z0-9]{40}\.png$')));
    });
  });

  group('multipart requests', () {
    late Application app;
    late Directory base;

    setUp(() async {
      base = Directory.systemTemp.createTempSync('daravel_upload');
      app = Application.configure(basePath: base.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (r) {
              r.post('/avatar', (req) async {
                final file = (await req.file('avatar'))!;
                final path = await file.store('avatars');
                final all = await req.all();
                return {
                  'name': all['name'],
                  'client': file.clientName,
                  'size': file.size,
                  'type': file.mimeType,
                  'stored': path,
                  'photos': (all['photos'] as List?)?.length,
                  'has': await req.hasFile('photos'),
                  'temp': file.path,
                };
              });
            },
          )
          .create();
      await app.boot();
    });
    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('fields, files and lists arrive like Laravel\'s', () async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/avatar',
          form: const {'name': 'Ana'},
          files: {
            'avatar': UploadedFile.fake.image('me.png', kilobytes: 3),
            'photos': [
              UploadedFile.fake.image('1.png'),
              UploadedFile.fake.image('2.gif'),
            ],
          },
        ),
      );
      expect(response.status, 200);
      final body = await response.bodyText();
      expect(body, contains('"name":"Ana"'));
      expect(body, contains('"client":"me.png"'));
      expect(body, contains('"size":3072'));
      expect(body, contains('"type":"image/png"'));
      expect(body, contains('"photos":2'));
      expect(body, contains('"has":true'));
      final stored = RegExp(r'"stored":"([^"]+)"').firstMatch(body)!.group(1)!;
      expect(
        File('${base.path}/storage/app/private/$stored').lengthSync(),
        3072,
      );
    });

    test('temporary files are deleted when the request ends', () async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/avatar',
          files: {'avatar': UploadedFile.fake.image('me.png')},
        ),
      );
      final body = await response.bodyText();
      final temp =
          (jsonDecode(body) as Map<String, Object?>)['temp']! as String;
      expect(File(temp).existsSync(), isFalse);
      expect(File(temp).parent.existsSync(), isFalse);
      expect(File(temp).parent.parent.path, Directory.systemTemp.path);
    });

    test(
      'each upload is in a directory that no other user can enter',
      () async {
        final modes = <String, int>{};
        final body = await parseMultipart(
          Stream.value(
            utf8.encode(
              [
                for (final name in ['a', 'b'])
                  '--b\r\nContent-Disposition: form-data; name="$name"; '
                      'filename="$name.txt"\r\n\r\n$name\r\n',
                '--b--\r\n',
              ].join(),
            ),
          ),
          'b',
        );
        for (final file in body.files) {
          final directory = File(file.path!).parent;
          expect(directory.listSync(), hasLength(1));
          modes[directory.path] = directory.statSync().mode & 0x1FF;
        }
        expect(modes, hasLength(2));
        if (!Platform.isWindows) {
          expect(modes.values, everyElement(0x1C0)); // rwx------
        }
        await deleteUploadedFiles(body.files);
        for (final path in modes.keys) {
          expect(Directory(path).existsSync(), isFalse);
        }
      },
    );

    test('a directory is left alone where the application put a file beside '
        'the upload', () async {
      final body = await parseMultipart(
        Stream.value(
          utf8.encode(
            '--b\r\nContent-Disposition: form-data; name="a"; '
            'filename="a.txt"\r\n\r\na\r\n--b--\r\n',
          ),
        ),
        'b',
      );
      final directory = File(body.files.single.path!).parent;
      addTearDown(() => directory.delete(recursive: true));
      final thumbnail = File('${directory.path}/thumbnail')
        ..writeAsStringSync('small');
      await deleteUploadedFiles(body.files);
      expect(directory.listSync().single.path, endsWith('thumbnail'));
      expect(thumbnail.readAsStringSync(), 'small');
    });

    test('a body over the limit answers 413', () async {
      final request = Request.fake(
        method: 'POST',
        path: '/api/avatar',
        files: {'avatar': UploadedFile.fake.create('big.bin', kilobytes: 64)},
      )..maxBodyBytes = 10 * 1024;
      expect((await app.handle(request)).status, 413);
    });

    test('a malformed body answers 400 instead of hanging', () async {
      const boundary = 'b';
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/avatar',
          // A bare CR inside a part header.
          body:
              '--$boundary\r\nContent-Disposition: form-data; '
              'name="x"\rbroken\r\n\r\nv\r\n--$boundary--\r\n',
          headers: const {
            'content-type': 'multipart/form-data; boundary=$boundary',
            'accept': 'application/json',
          },
        ),
      );
      expect(response.status, 400);
    });
  });

  group('a body that ends or fails inside a part (#145)', () {
    late Directory temp;

    setUp(() => temp = Directory.systemTemp.createTempSync('daravel_mp_cut'));
    tearDown(() => temp.deleteSync(recursive: true));

    const boundary = 'cut';
    final fileHead = utf8.encode(
      '--$boundary\r\nContent-Disposition: form-data; name="title"\r\n\r\n'
      'Report\r\n--$boundary\r\nContent-Disposition: form-data; '
      'name="doc"; filename="a.bin"\r\nContent-Type: application/pdf'
      '\r\n\r\n',
    );
    final fieldHead = utf8.encode(
      '--$boundary\r\nContent-Disposition: form-data; name="note"\r\n\r\n',
    );

    /// Sends [chunks] and then ends the body with [end]: an error, or
    /// `null` for a plain end without the closing boundary.
    Future<MultipartBody> parse(List<List<int>> chunks, Object? end) {
      final body = StreamController<List<int>>();
      unawaited(() async {
        for (final chunk in chunks) {
          body.add(chunk);
          await Future<void>.delayed(Duration.zero);
        }
        if (end != null) {
          body.addError(end);
        }
        await body.close();
      }());
      return parseMultipart(body.stream, boundary, tempDirectory: temp)
      // A hang fails here instead of at the test timeout.
      .timeout(const Duration(seconds: 10));
    }

    final file = List<int>.filled(64 * 1024, 7);

    test('a connection error inside a file answers 400', () async {
      await expectLater(
        parse([fileHead, file], const SocketException('reset')),
        throwsA(
          isA<BadRequestHttpException>().having(
            (e) => e.message,
            'message',
            'Unexpected end of multipart body.',
          ),
        ),
      );
      expect(temp.listSync(), isEmpty, reason: 'the partial file is gone');
    });

    test('an end inside a file answers 400', () async {
      await expectLater(
        parse([fileHead, file], null),
        throwsA(isA<BadRequestHttpException>()),
      );
      expect(temp.listSync(), isEmpty);
    });

    test('an end inside a field answers 400', () async {
      await expectLater(
        parse([fieldHead, utf8.encode('half a val')], null),
        throwsA(isA<BadRequestHttpException>()),
      );
      expect(temp.listSync(), isEmpty);
    });

    test('the body limit inside a file stays a 413', () async {
      await expectLater(
        parse([fileHead, file], const PayloadTooLargeHttpException()),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
      expect(temp.listSync(), isEmpty);
    });

    test('a file that cannot be deleted does not keep the others', () async {
      final files = [
        for (final name in ['a', 'b', 'c'])
          UploadedFile.temporary(
            path: '${temp.path}/$name',
            clientName: name,
            clientMimeType: 'text/plain',
            size: 1,
            header: const [0x61],
          ),
      ];
      File(files[0].path!).writeAsStringSync('a');
      File(files[1].path!).writeAsStringSync('b');
      File(files[2].path!).writeAsStringSync('c');
      await IOOverrides.runZoned(
        () => expectLater(
          deleteUploadedFiles(files),
          throwsA(isA<FileSystemException>()),
        ),
        createFile: (path) =>
            path.endsWith('/a') ? _Undeletable(path) : _realFile(path),
      );
      expect(temp.listSync().map((f) => f.uri.pathSegments.last), ['a']);
    });

    test('files written before the cut are deleted too', () async {
      await expectLater(
        parse([
          fileHead,
          file,
          utf8.encode('\r\n'),
          utf8.encode(
            '--$boundary\r\nContent-Disposition: form-data; name="b"; '
            'filename="b.bin"\r\n\r\n',
          ),
          file,
        ], null),
        throwsA(isA<BadRequestHttpException>()),
      );
      expect(temp.listSync(), isEmpty);
    });

    test('a part header that is not UTF-8 answers 400', () async {
      // As a client writes the name `café.txt` in Latin-1.
      final body = latin1.encode(
        '--$boundary\r\nContent-Disposition: form-data; name="doc"; '
        'filename="caf\xe9.txt"\r\n\r\nx\r\n--$boundary--\r\n',
      );
      await expectLater(
        parseMultipart(Stream.value(body), boundary, tempDirectory: temp),
        throwsA(
          isA<BadRequestHttpException>().having(
            (e) => e.message,
            'message',
            'Malformed multipart body: a part header is not UTF-8.',
          ),
        ),
      );
      expect(temp.listSync(), isEmpty);
    });

    test(
      'a file name with the path of Windows is the last part of it',
      () async {
        for (final (sent, name) in [
          (r'C:\fakepath\name.png', 'name.png'),
          (r'C:\\fakepath\\name.png', 'name.png'),
          (r'say \"hi\".png', 'say "hi".png'),
        ]) {
          final result = await parseMultipart(
            Stream.value(
              utf8.encode(
                '--$boundary\r\ncontent-disposition: form-data; name="doc"; '
                'filename="$sent"\r\n\r\nabc\r\n--$boundary--\r\n',
              ),
            ),
            boundary,
            tempDirectory: temp,
          );
          expect(result.files.single.clientName, name);
          await deleteUploadedFiles(result.files);
        }
      },
    );

    test('a complete body in any chunking still parses', () async {
      final content = List<int>.filled(3000, 7);
      final whole = <int>[
        ...fileHead,
        ...content,
        ...utf8.encode('\r\n--$boundary--\r\n'),
      ];
      for (final size in [1, 7, 1000, whole.length]) {
        // Synchronous chunks: the parts and their ends arrive back to back.
        final result = await parseMultipart(
          Stream.fromIterable([
            for (var i = 0; i < whole.length; i += size)
              whole.sublist(i, (i + size).clamp(0, whole.length)),
          ]),
          boundary,
          tempDirectory: temp,
        ).timeout(const Duration(seconds: 10));
        expect(result.fields['title'], 'Report');
        expect(result.files.single.size, content.length);
        for (final upload in result.files) {
          await upload.delete();
        }
      }
    });

    test('a body may end without a CRLF and go on after its end '
        '(RFC 2046 §5.1.1), however it is cut', () async {
      const field =
          '--$boundary\r\nContent-Disposition: form-data; name="title"\r\n\r\n'
          'Report\r\n';
      for (final parts in ['', field]) {
        for (final after in ['', '\r\n', '\r\n\r\n', '\r\nmore', '\n']) {
          final whole = utf8.encode('$parts--$boundary--$after');
          for (var cut = 0; cut <= whole.length; cut++) {
            final result =
                await parseMultipart(
                  Stream.fromIterable([
                    whole.sublist(0, cut),
                    whole.sublist(cut),
                  ]),
                  boundary,
                  tempDirectory: temp,
                ).timeout(
                  const Duration(seconds: 5),
                  onTimeout: () => fail('No end: ${[parts, after, cut]}'),
                );
            expect(
              result.fields,
              parts.isEmpty ? isEmpty : {'title': 'Report'},
            );
          }
        }
      }
    });
  });

  test('one file more than allowed answers 400, and none is left', () async {
    final temp = Directory.systemTemp.createTempSync('daravel_files_');
    addTearDown(() => temp.deleteSync(recursive: true));
    Future<MultipartBody> parse(int files, {String name = 'a.txt'}) {
      final parts = [
        for (var i = 0; i < files; i++)
          '--b\r\nContent-Disposition: form-data; name="f$i"; '
              'filename="$name"\r\n\r\nx\r\n',
      ];
      return parseMultipart(
        Stream.value(utf8.encode('${parts.join()}--b--\r\n')),
        'b',
        limits: const MultipartLimits(maxFiles: 2),
        tempDirectory: temp,
      );
    }

    for (final file in (await parse(2)).files) {
      await file.delete();
    }
    await expectLater(parse(3), throwsA(isA<BadRequestHttpException>()));
    expect(temp.listSync(), isEmpty);

    // Only `filename*` is written as a charset, two quotes and the name.
    final odd = (await parse(1, name: "it''s%20it.txt")).files.single;
    expect(odd.clientName, "it''s%20it.txt");
    await odd.delete();
  });
}
