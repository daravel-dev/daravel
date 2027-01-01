import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A body whose read was refused, failed or was given up, and what the next
/// one who asks for it gets.
void main() {
  Request streamed(
    Stream<List<int>> body, {
    String type = 'text/plain',
    int? length,
  }) => Request.fromHttpRequest(
    _Incoming(body, {
      'host': ['localhost'],
      'content-type': [type],
      if (length != null) 'content-length': ['$length'],
    }),
    id: 'read-again',
  );

  group('refused for its declared length, it is still unread', () {
    const multipart =
        '--b\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n--b--\r\n';
    Request tooLarge() => streamed(
      Stream.value(utf8.encode(multipart)),
      type: 'multipart/form-data; boundary=b',
      length: multipart.length,
    )..maxBodyBytes = 10;

    test('by bodyStream()', () async {
      final request = tooLarge();
      await expectLater(
        request.bodyStream().toList(),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
      expect(request.hasUnreadBody, isTrue);
      expect(request.bodyStreamedAway, isFalse);
      request.maxBodyBytes = 1000;
      expect(utf8.decode(await request.bytes()), multipart);
    });

    test('by body() of a multipart form', () async {
      final request = tooLarge();
      for (var i = 0; i < 2; i++) {
        await expectLater(
          request.body(),
          throwsA(isA<PayloadTooLargeHttpException>()),
        );
        expect(request.hasUnreadBody, isTrue);
      }
      request.maxBodyBytes = 1000;
      expect(await request.body(), {'a': '1'});
    });
  });

  group('a body that cannot be parsed is refused each time', () {
    Request json(String body, {int? maxDepth}) => Request.fake(
      method: 'POST',
      body: body,
      headers: {'content-type': 'application/json'},
    )..maxJsonDepth = maxDepth;

    for (final (name, make) in [
      ('malformed JSON', () => json('{bad')),
      ('JSON nested too deeply', () => json('[[[[1]]]]', maxDepth: 2)),
      (
        'a multipart form that is cut off',
        () => streamed(
          Stream.value(
            utf8.encode(
              '--b\r\nContent-Disposition: form-data; name="a"\r\n\r\n1',
            ),
          ),
          type: 'multipart/form-data; boundary=b',
        ),
      ),
    ]) {
      test(name, () async {
        final request = make();
        Object? first;
        try {
          await request.body();
        } on Object catch (error) {
          first = error;
        }
        expect(first, isA<HttpException>());
        await expectLater(request.body(), throwsA(same(first)));
        await expectLater(request.all(), throwsA(same(first)));
        await expectLater(request.input<String>('a'), throwsA(same(first)));
      });
    }
  });

  group('two at once', () {
    const form =
        '--b\r\nContent-Disposition: form-data; name="status"\r\n\r\n'
        'sent\r\n--b--\r\n';
    final late = StreamController<List<int>>.broadcast(sync: true);
    tearDownAll(late.close);

    /// A body that comes when [late] says so.
    Request slow(String body, String type) => streamed(
      late.stream.take(1).map((_) => utf8.encode(body)),
      type: type,
      length: body.length,
    );
    Request json() => slow('{"original":1}', 'application/json');

    test('two merge() keep the fields of both', () async {
      for (final request in [
        json(),
        Request.fake(method: 'POST', json: {'original': 1}),
      ]) {
        final both = [
          request.merge({'a': 2}),
          request.merge({'b': 3}),
        ];
        await pumpEventQueue();
        late.add(const [0]);
        await Future.wait(both);
        expect(await request.all(), {'original': 1, 'a': 2, 'b': 3});
      }
    });

    test('the input goes through a transformer once', () async {
      final request = json();
      var runs = 0;
      request.addInputTransformer((_, _) => ++runs);
      final all = Future.wait([
        request.all(),
        request.all(),
        request.input<int>('original'),
        request.has('original'),
      ]);
      await pumpEventQueue();
      late.add(const [0]);
      expect(await all, [
        {'original': 1},
        {'original': 1},
        1,
        true,
      ]);
      expect(runs, 1);
    });

    test('replace() while a form is read stays', () async {
      final request = slow(form, 'multipart/form-data; boundary=b');
      final reading = request.body();
      await pumpEventQueue();
      request.replace({'status': 'replaced'});
      expect(await request.all(), {'status': 'replaced'});
      late.add(const [0]);
      expect(await reading, {'status': 'replaced'});
      expect(await request.body(), {'status': 'replaced'});
      expect(await request.all(), {'status': 'replaced'});
    });
  });

  test('a form that is here already may be let in by a higher limit', () async {
    const form =
        '--b\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n--b--\r\n';
    final request = Request.fake(
      method: 'POST',
      body: form,
      headers: {'content-type': 'multipart/form-data; boundary=b'},
    )..maxBodyBytes = 10;
    for (var i = 0; i < 2; i++) {
      await expectLater(
        request.body(),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
    }
    request.maxBodyBytes = 1000;
    expect(await request.body(), {'a': '1'});
  });

  test('what was read as a stream still counts after bytes()', () async {
    final request = streamed(Stream.value(utf8.encode('twelve bytes')));
    await request.bodyStream().drain<void>();
    expect(request.bodyBytesRead, 12);
    expect(await request.bytes(), isEmpty);
    expect(request.bodyBytesRead, 12);
    request.maxBodyBytes = 5;
    expect(
      request.enforceLimitOnBodyRead,
      throwsA(isA<PayloadTooLargeHttpException>()),
    );
  });

  for (final (name, read) in <(String, Future<Object?> Function(Request))>[
    ('bodyStream()', (request) => request.bodyStream().toList()),
    ('body() of a form', (request) => request.body()),
  ]) {
    test('a body that somebody else listens to is an error: $name', () async {
      final source = StreamController<List<int>>();
      source.stream.listen((_) {});
      final uncaught = <Object>[];
      final told = Completer<Object?>();
      unawaited(
        runZonedGuarded(() async {
          final request = streamed(
            source.stream,
            type: 'multipart/form-data; boundary=b',
          );
          try {
            await read(request);
            told.complete('nothing');
          } on Object catch (error) {
            told.complete(error);
          }
        }, (error, _) => uncaught.add(error)),
      );
      expect(
        await told.future.timeout(const Duration(seconds: 5)),
        isA<StateError>(),
      );
      expect(uncaught, isEmpty);
      await source.close();
    });
  }

  test('replace() puts another body in the place of a bad one', () async {
    final request = Request.fake(
      method: 'POST',
      body: '{bad',
      headers: {'content-type': 'application/json'},
    );
    await expectLater(request.body(), throwsA(isA<HttpException>()));
    request.replace({'a': 1});
    expect(await request.input<int>('a'), 1);
  });

  test('a stream that was cancelled is not refused later', () async {
    final source = StreamController<List<int>>();
    addTearDown(source.close);
    final request = streamed(source.stream);
    final errors = <Object>[];
    final reading = request.bodyStream().listen((_) {}, onError: errors.add);
    source.add([1]);
    await pumpEventQueue();
    await reading.cancel();
    // What is left of it is the server's from here on, to close behind the
    // answer.
    expect(request.bodyRefusedWhileReading, isTrue);
    await request.releaseRefusedBody();
    request.abortBodyRead(const PayloadTooLargeHttpException());
    expect(request.bodyRefusedWhileReading, isFalse);
    expect(errors, isEmpty);
  });

  test('two who ask at the same moment get the same body', () async {
    for (final (type, text) in [
      ('application/json', '{"a":1,"b":2}'),
      (
        'multipart/form-data; boundary=b',
        '--b\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n'
            '--b\r\nContent-Disposition: form-data; name="b"\r\n\r\n2\r\n--b--\r\n',
      ),
    ]) {
      final request = streamed(Stream.value(utf8.encode(text)), type: type);
      final both = await Future.wait([
        request.input<Object>('a'),
        request.input<Object>('b'),
      ]);
      expect(both.map((value) => '$value'), ['1', '2'], reason: type);
    }
  });

  test('a body that went over the limit while it was read', () async {
    final request = streamed(
      Stream.fromIterable([utf8.encode('{"a":'), utf8.encode('"12345678"}')]),
      type: 'application/json',
    )..maxBodyBytes = 10;
    for (final read in [request.body, request.bytes, request.all]) {
      await expectLater(read(), throwsA(isA<PayloadTooLargeHttpException>()));
    }
    await expectLater(
      request.bodyStream().toList(),
      throwsA(isA<PayloadTooLargeHttpException>()),
    );
  });

  group('who asks from an error zone of its own', () {
    Future<Object?> inOwnZone(Future<Object?> Function() read) {
      final told = Completer<Object?>();
      runZonedGuarded(() async {
        try {
          told.complete(await read());
        } on Object catch (error) {
          told.complete(error);
        }
      }, (error, _) => told.complete('uncaught: $error'));
      return told.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => 'never told',
      );
    }

    for (final (what, type) in [
      ('bytes', 'text/plain'),
      ('form', 'multipart/form-data; boundary=b'),
    ]) {
      test(
        'hears of the failure too, meanwhile and afterwards ($what)',
        () async {
          final body = StreamController<List<int>>();
          addTearDown(body.close);
          final request = streamed(body.stream, type: type)..maxBodyBytes = 4;
          final first = expectLater(
            request.body(),
            throwsA(isA<PayloadTooLargeHttpException>()),
          );
          final meanwhile = inOwnZone(request.body);
          body.add(utf8.encode('--b\r\n'));
          await first;
          expect(await meanwhile, isA<PayloadTooLargeHttpException>());
          expect(
            await inOwnZone(request.body),
            isA<PayloadTooLargeHttpException>(),
          );
        },
      );
    }
  });

  test('bytes that could not be read are not empty after the form', () async {
    final request = streamed(
      Stream.fromIterable([utf8.encode('--b\r\n'), utf8.encode('12345678')]),
      type: 'multipart/form-data; boundary=b',
    )..maxBodyBytes = 8;
    for (final read in [request.bytes, request.body, request.bytes]) {
      await expectLater(read(), throwsA(isA<PayloadTooLargeHttpException>()));
    }
  });

  test('a stream asked for while the bytes are read has them', () async {
    final request = streamed(Stream.value(utf8.encode('12345')));
    final bytes = request.bytes();
    final stream = request.bodyStream();
    expect(utf8.decode(await bytes), '12345');
    expect(await utf8.decodeStream(stream), '12345');
  });

  test('a form that went over the limit is no empty body of bytes', () async {
    Request form() => streamed(
      Stream.fromIterable([utf8.encode('--b\r\n'), utf8.encode('12345678')]),
      type: 'multipart/form-data; boundary=b',
    )..maxBodyBytes = 8;
    for (final read in <Future<Object?> Function(Request)>[
      (request) => request.bytes(),
      (request) => request.bodyStream().toList(),
      (request) => request.body(),
    ]) {
      final request = form();
      await expectLater(
        request.body(),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
      await expectLater(
        read(request),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
    }
  });

  test(
    'a stream that somebody listens to already is an error each time',
    () async {
      final body = Stream.value(utf8.encode('12345'));
      final request = streamed(body);
      body.listen((_) {});
      for (var i = 0; i < 2; i++) {
        await expectLater(
          request.bytes().timeout(const Duration(seconds: 5)),
          throwsStateError,
        );
      }
    },
  );

  for (final (what, chunk, error) in [
    ('too large', '{"a":1}', isA<PayloadTooLargeHttpException>()),
    ('cut off', null, isA<ClientDisconnectedException>()),
  ]) {
    test(
      'a stream that is $what after somebody asked for the fields',
      () async {
        final source = StreamController<List<int>>();
        final request = streamed(source.stream, type: 'application/json')
          ..maxBodyBytes = 5;
        final read = expectLater(request.bodyStream().toList(), throwsA(error));
        // Another one that asks at once: the stream has the body.
        expect(await request.all(), isEmpty);
        chunk == null
            ? source.addError(const SocketException('Connection reset'))
            : source.add(utf8.encode(chunk));
        await read;
        await expectLater(request.bytes(), throwsA(error));
        await expectLater(request.body(), throwsA(error));
        await expectLater(request.all(), throwsA(error));
        request.replace({'b': 2});
        expect(await request.all(), {'b': 2});
        source.close().ignore();
      },
    );
  }

  test('what replace() gave stays when the stream is refused', () async {
    final source = StreamController<List<int>>();
    final request = streamed(source.stream, type: 'application/json')
      ..maxBodyBytes = 5;
    final read = expectLater(
      request.bodyStream().toList(),
      throwsA(isA<PayloadTooLargeHttpException>()),
    );
    request.replace({'b': 2});
    source.add(utf8.encode('{"a":1}'));
    await read;
    expect(await request.body(), {'b': 2});
    expect(await request.all(), {'b': 2});
    source.close().ignore();
  });

  test('refused unread after somebody asked for the fields', () async {
    const json = '{"a":1}';
    final request = streamed(
      Stream.value(utf8.encode(json)),
      type: 'application/json',
      length: json.length,
    )..maxBodyBytes = 5;
    final stream = request.bodyStream();
    expect(await request.body(), isNull);
    expect(await request.all(), isEmpty);
    await expectLater(
      stream.toList(),
      throwsA(isA<PayloadTooLargeHttpException>()),
    );
    request.maxBodyBytes = 10;
    expect(await request.body(), {'a': 1});
    expect(await request.all(), {'a': 1});
  });
}

final class _Incoming extends StreamView<Uint8List> implements HttpRequest {
  _Incoming(Stream<List<int>> body, Map<String, List<String>> headers)
    : headers = _Headers(headers),
      super(body.map(Uint8List.fromList));

  @override
  final HttpHeaders headers;
  @override
  String get method => 'POST';
  @override
  String get protocolVersion => '1.1';
  @override
  Uri get uri => Uri(path: '/again');
  @override
  HttpConnectionInfo? get connectionInfo => null;
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Headers implements HttpHeaders {
  _Headers(this._values);

  final Map<String, List<String>> _values;

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];
  @override
  void forEach(void Function(String name, List<String> values) action) =>
      _values.forEach(action);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
