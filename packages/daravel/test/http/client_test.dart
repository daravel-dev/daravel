import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
  });
  tearDown(() => app.shutdown());

  group('fake', () {
    test('stubs by pattern, records requests and asserts', () async {
      await app.run(() async {
        final http = Http.fake({
          'api.stripe.com/v1/*': Http.response({'id': 'ch_1'}, 201),
          'example.org/*': (ClientRequest r) =>
              Http.response('echo ${r.method}'),
        });
        final charge = await Http.withToken('sk_test')
            .post('https://api.stripe.com/v1/charges', json: {'amount': 5000});
        expect(charge.status, 201);
        expect(charge.json('id'), 'ch_1');
        expect(charge.successful, isTrue);
        expect((await Http.delete('http://example.org/x')).body, 'echo DELETE');
        expect((await Http.get('https://other.test/')).status, 200);

        http
          ..assertSentCount(3)
          ..assertSent(
            (r) =>
                r.url.host == 'api.stripe.com' &&
                r.json('amount') == 5000 &&
                r.header('authorization') == 'Bearer sk_test' &&
                r.isJson,
          )
          ..assertNotSent((r) => r.method == 'PUT');
        expect(() => http.assertNothingSent(), throwsStateError);
      });
    });

    test('sequences, retries and failed responses', () async {
      await app.run(() async {
        final http = Http.fake({
          'flaky.test/*': Http.sequence([
            Http.response({'error': 'busy'}, 503),
            Http.response({'error': 'busy'}, 503),
            Http.response({'ok': true}),
          ]),
        });
        final response = await Http.retry(
          3,
          delay: Duration.zero,
        ).get('https://flaky.test/status');
        expect(response.ok, isTrue);
        expect(response.json('ok'), isTrue);
        http.assertSentCount(3);

        final failed = Http.response({'message': 'nope'}, 422);
        expect(failed.clientError, isTrue);
        expect(failed.json('message'), 'nope');
        expect(
          failed.throwIfFailed,
          throwsA(
            isA<RequestException>().having(
              (e) => e.response.status,
              'status',
              422,
            ),
          ),
        );
        expect(failed.throwIfServerError(), same(failed));
      });
    });

    test('preventStrayRequests throws for unstubbed URLs', () async {
      await app.run(() async {
        Http.fake({'known.test/*': Http.response('ok')});
        Http.preventStrayRequests();
        expect((await Http.get('https://known.test/a')).body, 'ok');
        await expectLater(
          Http.get('https://elsewhere.example/'),
          throwsA(isA<StrayRequestException>()),
        );
      });
    });
  });

  group('network', () {
    late HttpServer server;
    final received = <Map<String, Object?>>[];

    setUp(() async {
      received.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        received.add({
          'method': request.method,
          'path': request.uri.path,
          'query': request.uri.queryParametersAll,
          'auth': request.headers.value('authorization'),
          'type': request.headers.contentType?.mimeType,
          'body': body,
        });
        if (request.uri.path == '/damaged') {
          request.response.headers.set('content-encoding', 'gzip');
        }
        if (request.uri.path == '/slow') {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        request.response
          ..statusCode = request.uri.path == '/missing' ? 404 : 200
          ..headers.contentType = ContentType.json
          ..headers.set('x-trace', 'abc')
          ..write(jsonEncode({'echo': body}));
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test('an answer that is not compressed as it says is a failed '
        'connection', () async {
      await app.run(() async {
        final url = 'http://127.0.0.1:${server.port}/damaged';
        final file = File(
          '${Directory.systemTemp.createTempSync('daravel_gz').path}/a',
        );
        addTearDown(() => file.parent.deleteSync(recursive: true));
        final failed = throwsA(
          isA<ConnectionException>()
              .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isTrue)
              .having((e) => e.isTimeout, 'isTimeout', isFalse),
        );
        await expectLater(Http.get(url), failed);
        await expectLater(Http.sinkToFile(file).get(url), failed);
        expect(file.parent.listSync(), isEmpty);
        received.clear();
        await expectLater(Http.retry(2, delay: Duration.zero).get(url), failed);
        expect(received, hasLength(2));
      });
    });

    test('a compressed answer that ends in the middle is a failed connection, '
        'and one of several parts or without a body is whole', () async {
      final text = utf8.encode('line of a report\n' * 5000);
      final zipped = gzip.encode(text);
      List<int> header(int flags) => [31, 139, 8, flags, 0, 0, 0, 0, 0, 3];
      final bodies = <String, List<int>>{
        '/whole': zipped,
        // One after the other, as a log that is compressed bit by bit.
        '/parts': [...zipped, ...zipped],
        '/empty': gzip.encode(const []),
        '/nothing': const [],
        '/half': zipped.sublist(0, zipped.length ~/ 2),
        '/head': zipped.sublist(0, 5),
        // All of the text, but not what says that it is all.
        '/end': zipped.sublist(0, zipped.length - 1),
        '/second': [...zipped, ...zipped.sublist(0, 30)],
        // In the header, whose parts may be longer than what is left: an extra
        // field, a file name and a comment.
        for (final length in [1, 10, 23, 0xffff])
          '/extra$length': [...header(4), length & 0xff, length >> 8],
        '/second-extra': [...zipped, ...header(4), 10, 0],
        '/name': [...header(8), 0x61],
        '/comment': [...header(16), 0x61],
        '/headed': [
          ...header(4 + 8 + 16),
          ...[2, 0, 1, 1, 0x61, 0, 0x62, 0],
          ...zipped.skip(10),
        ],
      };
      final cut = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(cut.close);
      cut.listen((socket) {
        socket.done.ignore();
        final asked = StringBuffer();
        socket.listen((bytes) async {
          asked.write(latin1.decode(bytes));
          if (!'$asked'.endsWith('\r\n\r\n')) return;
          final url = Uri.parse('$asked'.split(' ')[1]);
          final body = bodies[url.path]!;
          final length = url.hasQuery ? 'content-length: ${body.length}' : '';
          socket
            ..write(
              'HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\n'
              'connection: close\r\n$length${length.isEmpty ? '' : '\r\n'}\r\n',
            )
            ..add(body.take(3).toList());
          // Two pieces, but for the length: the flags are in the second one.
          if (!url.hasQuery) {
            await socket.flush();
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          socket.add(body.skip(3).toList());
          await socket.flush();
          await socket.close();
        }, onError: (Object _) {});
      });
      final folder = Directory.systemTemp.createTempSync('daravel_cut');
      addTearDown(() => folder.deleteSync(recursive: true));
      final file = File('${folder.path}/a');

      await app.run(() async {
        for (final query in ['', '?length']) {
          Future<ClientResponse> get(String path) =>
              Http.get('http://127.0.0.1:${cut.port}$path$query');
          expect((await get('/whole')).bodyBytes, text);
          expect((await get('/parts')).bodyBytes, [...text, ...text]);
          expect((await get('/empty')).bodyBytes, isEmpty);
          expect((await get('/nothing')).bodyBytes, isEmpty);
          expect((await get('/headed')).bodyBytes, text);
          for (final path in [
            '/half',
            '/head',
            '/end',
            '/second',
            ...bodies.keys.where((path) => path.contains('extra')),
            '/name',
            '/comment',
          ]) {
            final failed = throwsA(
              isA<ConnectionException>()
                  .having((e) => e.message, 'message', contains('cut short'))
                  .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isTrue),
            );
            await expectLater(get(path), failed, reason: '$path$query');
            await expectLater(
              Http.sinkToFile(file)
                  .get('http://127.0.0.1:${cut.port}$path$query'),
              failed,
              reason: 'to a file: $path$query',
            );
            expect(folder.listSync(), isEmpty);
          }
        }
      });
    });

    test('an interim answer is not taken for the answer', () async {
      final answered = <Socket>{};
      final hints = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(hints.close);
      hints.listen(
        (socket) => socket.listen((_) async {
          // The request may come in two pieces: one answer all the same.
          if (!answered.add(socket)) {
            return;
          }
          socket.write(
            'HTTP/1.1 103 Early Hints\r\nlink: </a.css>; rel=preload\r\n\r\n',
          );
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          socket.done.ignore(); // The client has closed it.
          socket.write(
            'HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\n\r\n',
          );
        }, onError: (Object _) {}),
      );
      await app.run(
        () => expectLater(
          Http.post('http://127.0.0.1:${hints.port}/', json: {'a': 1}),
          throwsA(
            isA<ConnectionException>()
                .having((e) => e.message, 'message', contains('103'))
                .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isTrue),
          ),
        ),
      );
    });

    test('sends headers, query and bodies; reads the response', () async {
      await app.run(() async {
        final base = 'http://127.0.0.1:${server.port}';
        final json = await Http.baseUrl(base)
            .withBasicAuth('ana', 'secret')
            .post('/orders', json: {'qty': 2});
        expect(json.status, 200);
        expect(json.header('x-trace'), 'abc');
        expect(json.json('echo'), '{"qty":2}');

        final form = await Http.baseUrl(base)
            .asForm()
            .post('orders', json: {'qty': 3});
        expect(form.json('echo'), 'qty=3');

        final nested = await Http.baseUrl(base).asForm().post(
          'orders',
          json: {
            'line_items': [
              {'price': 'p_1', 'quantity': 2},
            ],
            'tags': ['a', 'b c'],
            'coupon': null,
            'capture': false,
          },
        );
        expect(Uri.splitQueryString(nested.json('echo')! as String), {
          'line_items[0][price]': 'p_1',
          'line_items[0][quantity]': '2',
          'tags[0]': 'a',
          'tags[1]': 'b c',
          'capture': '0',
        });
        final typed = await Http.baseUrl(base)
            .withHeaders({'Content-Type': 'application/vnd.api+json'})
            .post('/orders', json: {'qty': 2});
        expect(typed.json('echo'), '{"qty":2}');

        final query = await Http.get(
          '$base/search',
          query: {
            'q': 'dart',
            'tags': ['a', 'b'],
          },
        );
        expect(query.successful, isTrue);
        final missing = await Http.get('$base/missing');
        expect(missing.status, 404);
        expect(missing.failed, isTrue);

        expect(
          received[0]['auth'],
          'Basic ${base64.encode(utf8.encode('ana:secret'))}',
        );
        expect(received[0]['type'], 'application/json');
        expect(received[1]['type'], 'application/x-www-form-urlencoded');
        expect(received[2]['type'], 'application/x-www-form-urlencoded');
        expect(received[3]['type'], 'application/vnd.api+json');
        expect(received[4]['query'], {
          'q': ['dart'],
          'tags': ['a', 'b'],
        });
      });
    });

    test('timeouts and unreachable hosts are ConnectionException', () async {
      await app.run(() async {
        await expectLater(
          Http.timeout(const Duration(milliseconds: 200))
              .get('http://127.0.0.1:${server.port}/slow'),
          throwsA(isA<ConnectionException>()),
        );
        final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = closed.port;
        await closed.close();
        await expectLater(
          Http.retry(2, delay: Duration.zero).get('http://127.0.0.1:$port/'),
          throwsA(isA<ConnectionException>()),
        );
      });
    });
  });
}
