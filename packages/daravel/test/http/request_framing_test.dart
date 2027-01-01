import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// A request with ambiguous body framing (`Transfer-Encoding: chunked`
/// next to a `Content-Length`, or `chunked` named twice) is answered 400
/// and its connection closed, and nothing after it is served (RFC 9112
/// §6.1). Over a real socket: the engine reads the framing from the
/// bytes, as `dart:io` does not always expose `Content-Length` when
/// `Transfer-Encoding` is present.
void main() {
  const malformed = '{"message":"Malformed request framing."}';
  late int echoed;
  late int followed;

  Future<ServerEngine> serve() async {
    echoed = 0;
    followed = 0;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.post('/echo', (request) async {
              echoed++;
              return {'body': latin1.decode(await request.bytes())};
            });
            router.get('/follow', (request) {
              followed++;
              return 'followed';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);
    return engine;
  }

  /// Sends [bytes] ([split] bytes at a time, if given) and reads what comes
  /// back until the server closes, or 3 s pass without it: the text, and
  /// whether it closed. What is sent in pieces has longer: a wait of 1 ms
  /// between two of them takes 16 on Windows.
  Future<(String, bool)> exchange(
    ServerEngine engine,
    List<int> bytes, {
    int? split,
  }) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final received = BytesBuilder();
    final closed = Completer<bool>();
    socket
        .timeout(
          Duration(
            milliseconds:
                3000 + (split == null ? 0 : 32 * bytes.length ~/ split),
          ),
          onTimeout: (sink) {
            if (!closed.isCompleted) {
              closed.complete(false);
            }
            sink.close();
          },
        )
        .listen(
          received.add,
          onError: (Object _) {
            if (!closed.isCompleted) {
              closed.complete(true);
            }
          },
          onDone: () {
            if (!closed.isCompleted) {
              closed.complete(true);
            }
          },
          cancelOnError: true,
        );
    try {
      if (split == null) {
        socket.add(bytes);
        await socket.flush();
      } else {
        for (
          var at = 0;
          at < bytes.length && !closed.isCompleted;
          at += split
        ) {
          final end = at + split < bytes.length ? at + split : bytes.length;
          socket.add(bytes.sublist(at, end));
          await Future.any([socket.flush(), closed.future]);
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
    } on SocketException {
      // The server closed while the rest was still being sent.
    }
    final didClose = await closed.future;
    return (latin1.decode(received.takeBytes()), didClose);
  }

  List<String> statuses(String text) => [
    for (final match in RegExp(r'HTTP/1\.[01] (\d{3})').allMatches(text))
      match.group(1)!,
  ];

  const post = 'POST /echo HTTP/1.1\r\nHost: localhost\r\n';
  const chunkedBody = '5\r\nhello\r\n0\r\n\r\n';
  const follow = 'GET /follow HTTP/1.1\r\nHost: localhost\r\n\r\n';
  const lastFollow =
      'GET /follow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n';

  /// What dart:io 3.14 refuses itself, each followed by a request with
  /// ambiguous framing: should a later SDK accept the first, the second
  /// must still never be served ([RequestFraming] fails closed).
  const failsInDartIo = [
    (
      'a trailer after the last chunk',
      '${post}Transfer-Encoding: chunked\r\n\r\n0\r\nX-T: 1\r\n\r\n',
    ),
    ('a Content-Length list', '${post}Content-Length: 3,3\r\n\r\nabc'),
    (
      'two equal Content-Length lines',
      '${post}Content-Length: 3\r\nContent-Length: 3\r\n\r\nabc',
    ),
  ];
  const ambiguous =
      '${post}Transfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n'
      '0\r\n\r\n';

  group('refused with 400, the connection closed, nothing after it '
      'served', () {
    for (final (label, head) in [
      (
        'chunked, then a Content-Length',
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n',
      ),
      (
        'a Content-Length, then chunked',
        '${post}Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n',
      ),
      (
        'chunked with a Content-Length of 0',
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n',
      ),
      (
        'chunked with two equal Content-Length lines',
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n'
            'Content-Length: 15\r\n\r\n',
      ),
      (
        'gzip, chunked with a Content-Length',
        '${post}Content-Length: 15\r\nTransfer-Encoding: gzip, chunked\r\n'
            '\r\n',
      ),
      (
        'chunked, chunked',
        '${post}Transfer-Encoding: chunked, chunked\r\n\r\n',
      ),
      (
        'chunked on two lines',
        '${post}Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n'
            '\r\n',
      ),
      (
        'chunked after an empty list element, then chunked',
        '${post}Transfer-Encoding: ,chunked\r\nTransfer-Encoding: chunked\r\n'
            '\r\n',
      ),
      (
        'gzip, an empty list element and chunked, then chunked',
        '${post}Transfer-Encoding: gzip,,chunked\r\n'
            'Transfer-Encoding: chunked\r\n\r\n',
      ),
      (
        'chunked twice on one line, the first after an empty list element',
        '${post}Transfer-Encoding: ,chunked,chunked\r\n\r\n',
      ),
      (
        'a GET, chunked with a Content-Length',
        'GET /follow HTTP/1.1\r\nHost: localhost\r\n'
            'Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n',
      ),
      // White space for Dart's trim(), and none in HTTP (RFC 9110 §5.6.3):
      // it names no coding that somebody in front of the server has to know.
      for (final (label, value) in const [
        ('behind it a vertical tab', 'chunked\x0b'),
        ('before it a form feed', '\x0cchunked'),
        ('behind it a NEL', 'chunked\x85'),
        ('before it a no-break space', 'gzip, \xa0chunked'),
      ])
        ('chunked, $label', '${post}Transfer-Encoding: $value\r\n\r\n'),
      (
        'lines ended by LF alone',
        'POST /echo HTTP/1.1\nHost: localhost\nTransfer-Encoding: chunked\n'
            'Content-Length: 15\n\n',
      ),
    ]) {
      test(label, () async {
        final engine = await serve();
        final (text, closed) = await exchange(
          engine,
          latin1.encode('$head$chunkedBody$follow$follow'),
        );
        expect(statuses(text), ['400'], reason: text);
        expect(text, contains(malformed));
        expect(text.toLowerCase(), contains('connection: close'));
        expect(closed, isTrue);
        expect(echoed, 0);
        expect(followed, 0);
      });
    }

    test('after a request served on the same connection', () async {
      final engine = await serve();
      final (text, closed) = await exchange(
        engine,
        latin1.encode(
          '${post}Content-Length: 3\r\n\r\nabc'
          '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n'
          '$chunkedBody$follow',
        ),
      );
      expect(statuses(text), ['200', '400'], reason: text);
      expect(text, contains('{"body":"abc"}'));
      expect(text, contains(malformed));
      expect(closed, isTrue);
      expect(echoed, 1);
      expect(followed, 0);
    });

    for (final split in [1, 2, 3, 7]) {
      test('sent $split bytes at a time', () async {
        final engine = await serve();
        final (text, closed) = await exchange(
          engine,
          latin1.encode(
            '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n'
            '$chunkedBody$follow',
          ),
          split: split,
        );
        expect(statuses(text), ['400'], reason: text);
        expect(text, contains(malformed));
        expect(closed, isTrue);
        expect(followed, 0);
      });
    }
  });

  test('an upgrade to HTTP/2, as Java asks for it: the body arrives, and the '
      'connection goes on', () async {
    for (final split in [null, 1]) {
      final engine = await serve();
      final (text, _) = await exchange(
        engine,
        latin1.encode(
          'POST /echo HTTP/1.1\r\nConnection: Upgrade, HTTP2-Settings\r\n'
          'Content-Length: 5\r\nHost: a\r\n'
          'HTTP2-Settings: AAEAAEAAAAIAAAABAAMAAABkAAQBAAAAAAUAAEAA\r\n'
          'Upgrade: h2c\r\n\r\nhello$lastFollow',
        ),
        split: split,
      );
      expect(statuses(text), ['200', '200'], reason: text);
      expect(text, contains('hello'));
    }
  });

  group('more than one Host line', () {
    const refused = '{"message":"Malformed request URI or Host."}';
    for (final (label, head) in [
      ('two that differ', 'GET /follow HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n'),
      ('two alike', 'GET /follow HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n'),
      (
        'in other capitals, apart, one empty',
        'GET /follow HTTP/1.1\r\nHOST:\r\nAccept: */*\r\nhost: b\r\n\r\n',
      ),
      ('HTTP/1.0', 'GET /follow HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n'),
      ('lines ended by LF alone', 'GET /follow HTTP/1.1\nHost: a\nHost: b\n\n'),
      (
        'with a Content-Length',
        '${post}Host: b\r\nContent-Length: 5\r\n\r\nhello',
      ),
      (
        'with a chunked body',
        '${post}Host: b\r\nTransfer-Encoding: chunked\r\n\r\n$chunkedBody',
      ),
      (
        'on an upgrade',
        'GET /follow HTTP/1.1\r\nHost: a\r\nHost: b\r\n'
            'Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n',
      ),
    ]) {
      for (final split in [null, 1]) {
        test('$label${split == null ? '' : ', a byte at a time'}', () async {
          final engine = await serve();
          final (text, closed) = await exchange(
            engine,
            latin1.encode('$head$follow'),
            split: split,
          );
          expect(statuses(text), ['400'], reason: text);
          expect(text, contains(refused));
          expect(closed, isTrue);
          expect(echoed, 0);
          expect(followed, 0);
        });
      }
    }

    test(
      'one per request, and headers that only look like it, are served',
      () async {
        final engine = await serve();
        const alike =
            'GET /follow HTTP/1.1\r\nHost: localhost\r\nHosts: a\r\n'
            'X-Host: b\r\nX-Note: a\r\n Host: c\r\n\r\n';
        final (text, _) = await exchange(
          engine,
          latin1.encode('$alike$alike$lastFollow'),
        );
        expect(statuses(text), ['200', '200', '200'], reason: text);
      },
    );
  });

  group('plain framing is served as before', () {
    for (final (label, head, body, expected) in [
      (
        'chunked',
        '${post}Transfer-Encoding: chunked\r\n\r\n',
        chunkedBody,
        'hello',
      ),
      (
        'Chunked, in capitals',
        '${post}Transfer-Encoding: CHUNKED\r\n\r\n',
        chunkedBody,
        'hello',
      ),
      (
        'gzip, chunked',
        '${post}Transfer-Encoding: gzip, chunked\r\n\r\n',
        chunkedBody,
        'hello',
      ),
      (
        'chunked once, after empty list elements',
        '${post}Transfer-Encoding: ,,chunked\r\n\r\n',
        chunkedBody,
        'hello',
      ),
      ('a Content-Length', '${post}Content-Length: 3\r\n\r\n', 'abc', 'abc'),
      (
        'a folded header before chunked',
        '${post}X-Note: a\r\n b\r\nTransfer-Encoding: chunked\r\n\r\n',
        chunkedBody,
        'hello',
      ),
      (
        'chunks with extensions',
        '${post}Transfer-Encoding: chunked\r\n\r\n',
        '2;a=b\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n',
        'hello',
      ),
      (
        'a header holding "Content-Length" in its value',
        '${post}X-Note: Content-Length: 9\r\n'
            'Transfer-Encoding: chunked\r\n\r\n',
        chunkedBody,
        'hello',
      ),
    ]) {
      for (final split in [null, 1]) {
        test('$label${split == null ? '' : ', a byte at a time'}', () async {
          final engine = await serve();
          final (text, closed) = await exchange(
            engine,
            latin1.encode('$head$body$follow$lastFollow'),
            split: split,
          );
          expect(
            statuses(text),
            ['200', '200', '200'],
            reason:
                '${closed ? 'the server closed' : 'the client gave up after a while without a byte'}\n$text',
          );
          expect(text, contains('{"body":"$expected"}'));
          expect(closed, isTrue);
          expect(echoed, 1);
          expect(followed, 2);
        });
      }
    }

    test('a body that reads like a refused head is a body', () async {
      final engine = await serve();
      const inner =
          '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n';
      final (text, closed) = await exchange(
        engine,
        latin1.encode(
          '${post}Content-Length: ${inner.length}\r\n\r\n$inner'
          '${post}Transfer-Encoding: chunked\r\n\r\n'
          '${inner.length.toRadixString(16)}\r\n$inner\r\n0\r\n\r\n'
          '$lastFollow',
        ),
      );
      expect(statuses(text), ['200', '200', '200'], reason: text);
      expect(echoed, 2);
      expect(followed, 1);
      expect(closed, isTrue);
    });
  });

  test('what dart:io refuses itself gets no answer from the engine, as '
      'before', () async {
    final engine = await serve();
    for (final head in [
      '${post}Transfer-Encoding: gzip\r\nContent-Length: 15\r\n\r\n',
      '${post}Transfer-Encoding: chunked, gzip\r\n\r\n',
      '${post}Content-Length: 15\r\nContent-Length: 16\r\n\r\n',
      '${post}Content-Length: +15\r\n\r\n',
    ]) {
      final (text, closed) = await exchange(
        engine,
        latin1.encode('$head$chunkedBody$follow'),
      );
      expect(text, isEmpty, reason: head);
      expect(closed, isTrue);
    }
    expect(echoed, 0);
    expect(followed, 0);
  });

  for (final (label, first) in failsInDartIo) {
    test('after $label, an ambiguous request is never served', () async {
      final engine = await serve();
      final (text, closed) = await exchange(
        engine,
        latin1.encode('$first$ambiguous$follow'),
      );
      expect(statuses(text), isNot(contains('200')), reason: text);
      expect(closed, isTrue);
      // At most the first reached its route (a trailer fails in its body,
      // after the head): the ambiguous one never does.
      expect(echoed, lessThanOrEqualTo(1));
      expect(followed, 0);
    });
  }

  /// Chunk lines of another form than RFC 9112 §7.1 has, all of which dart:io
  /// takes.
  final oddChunks = {
    'a size that LF alone ends': '5\nhello\r\n0\r\n\r\n',
    'an extension that LF alone ends': '5;a\nhello\r\n0\r\n\r\n',
    'data that LF alone ends': '5\r\nhello\n0\r\n\r\n',
    'a last chunk that LF alone ends': '5\r\nhello\r\n0\n\r\n',
    'an end of LF alone': '5\r\nhello\r\n0\r\n\n',
    'an end with a second CR': '5\r\nhello\r\n0\r\n\r\r\n',
    'no size': '5\r\nhello\r\n\r\n\r\n',
    'no size but an extension': '5\r\nhello\r\n;a\r\n\r\n',
    'a control byte in an extension': '5;a\x00\r\nhello\r\n0\r\n\r\n',
    'a size of more than 1 KiB': '${'0' * 1024}5\r\nhello\r\n0\r\n\r\n',
    'an extension of more than 1 KiB': '5;${'a' * 1024}\r\nhello\r\n0\r\n\r\n',
  };
  for (final MapEntry(key: label, value: body) in oddChunks.entries) {
    test('a chunked body with $label ends its connection: nothing after it is '
        'served', () async {
      final engine = await serve();
      final (text, closed) = await exchange(
        engine,
        latin1.encode('${post}Transfer-Encoding: chunked\r\n\r\n$body$follow'),
      );
      expect(statuses(text), isNot(contains('200')), reason: text);
      expect(closed, isTrue);
      expect(followed, 0);
    });
  }

  group('RequestFraming', () {
    /// What [framing] hands on of [stream], cut into chunks at [cuts].
    String handOn(String stream, List<int> cuts, {int? maxHeaders}) {
      final framing = RequestFraming(maxHeaders: maxHeaders);
      final bytes = latin1.encode(stream);
      final out = BytesBuilder();
      var from = 0;
      for (final cut in [...cuts, bytes.length]) {
        if (framing.take(Uint8List.sublistView(bytes, from, cut))
            case final handed?) {
          out.add(handed);
        }
        from = cut;
      }
      if (framing.flush() case final held?) {
        out.add(held);
      }
      return latin1.decode(out.takeBytes());
    }

    final marker = '${RequestFraming.marker}: 1\r\n';

    test('hands on the same bytes however they are cut', () {
      for (final stream in [
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n'
            '$chunkedBody$follow',
        '${post}Content-Length: 3\r\n\r\nabc'
            '${post}Transfer-Encoding: chunked\r\n'
            'Transfer-Encoding: chunked\r\n\r\n$chunkedBody$follow',
        '${post}X-A: b\r\n c\r\nTransfer-Encoding: chunked\r\n\r\n'
            '1a;x=y\r\n${'z' * 26}\r\n0\r\n\r\n$follow',
        'POST /echo HTTP/1.1\nTransfer-Encoding: chunked\n'
            'Content-Length: 3\n\n$chunkedBody',
        '${post}User-Agent: ${'u' * 45}\r\nCookie: ${'c' * 37}\r\n'
            'Connection: keep-alive\r\nContent-Length: 3\r\n\r\nabc'
            '${post}Accept: ${'a' * 29}\r\nTransfer-Encoding: chunked\r\n'
            'Content-Length: 3\r\n\r\n$chunkedBody$follow',
      ]) {
        final whole = handOn(stream, const []);
        // Each refuses its last head but the one that has none to refuse.
        expect(
          whole.endsWith('$marker\r\n0\r\n\r\n') ||
              whole.endsWith('$marker\n0\r\n\r\n'),
          !stream.contains('X-A: b'),
          reason: stream,
        );
        for (var cut = 1; cut < stream.length; cut++) {
          expect(handOn(stream, [cut]), whole, reason: 'cut at $cut');
        }
        expect(
          handOn(stream, [for (var at = 1; at < stream.length; at++) at]),
          whole,
        );
      }
    });

    test('a refused head: the marker before its empty line, an empty '
        'chunked body, nothing after', () {
      expect(
        handOn(
          '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n\r\n'
          '$chunkedBody$follow',
          const [],
        ),
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 15\r\n'
        '$marker\r\n0\r\n\r\n',
      );
    });

    test('a chunk line of another form: what dart:io fails on is handed on in '
        'place of the byte that makes it one, and nothing after', () {
      const chunkedPost = '${post}Transfer-Encoding: chunked\r\n\r\n';
      final random = Random(9112);
      String bodyOf(int chunks) => [
        for (var n = 0; n <= chunks; n++)
          () {
            final data = 'abc\r\n;0' * random.nextInt(3);
            final size = n == chunks ? 0 : data.length + 1;
            return [
              if (random.nextInt(30) > 0)
                '${'0' * random.nextInt(3)}${size.toRadixString(16)}',
              if (random.nextInt(4) == 0)
                ';a="\xe9 ${'b' * random.nextInt(9)}"',
              if (random.nextInt(60) == 0) ';\x07',
              if (random.nextInt(30) > 0) '\r',
              '\n',
              if (n < chunks) 'x$data',
              if (random.nextInt(30) > 0) '\r',
              if (n == chunks && random.nextInt(20) == 0) '\r',
              '\n',
            ].join();
          }(),
      ].join();
      var odd = 0;
      for (var round = 0; round < 5000; round++) {
        final body = bodyOf(random.nextInt(4));
        final stream = '$chunkedPost$body$follow';
        final at = _oddChunkByte(body);
        final expected = at < 0
            ? stream
            : '$chunkedPost${body.substring(0, at)}\r\x00';
        odd += at < 0 ? 0 : 1;
        expect(
          handOn(stream, [random.nextInt(stream.length + 1)]),
          expected,
          reason: jsonEncode(body),
        );
        expect(
          handOn(stream, [for (var i = 1; i < stream.length; i++) i]),
          expected,
          reason: 'a byte at a time: ${jsonEncode(body)}',
        );
      }
      // Bodies of both kinds, many of each.
      expect(odd, inInclusiveRange(1000, 4000));
      for (final body in oddChunks.values) {
        expect(
          handOn('$chunkedPost$body$follow', const []),
          '$chunkedPost${body.substring(0, _oddChunkByte(body))}\r\x00',
        );
      }
      // The longest line there may be.
      for (final line in ['${'0' * 1023}5', '5;${'a' * 1022}']) {
        final stream = '$chunkedPost$line\r\nhello\r\n0\r\n\r\n$follow';
        expect(handOn(stream, const []), stream);
      }
    });

    test('plain framing: handed on unchanged', () {
      for (final stream in [
        '${post}Transfer-Encoding: chunked\r\n\r\n$chunkedBody$follow',
        '${post}Content-Length: 3\r\n\r\nabc$follow',
        '${post}Content-Length: 0\r\n\r\n$follow',
        // Upgraded: what follows is no longer HTTP.
        'GET /ws HTTP/1.1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
            '\r\n${post}Transfer-Encoding: chunked\r\nContent-Length: 1\r\n\r\n',
      ]) {
        expect(handOn(stream, const []), stream);
      }
    });

    test('an upgrade to anything but a WebSocket is taken out of '
        'Connection, wherever the network cuts the head', () {
      const rest = 'Content-Length: 5\r\nHost: a\r\nHTTP2-Settings: AAE\r\n';
      for (final (sent, handed) in [
        // As Java's HttpClient sends it.
        (
          'POST /echo HTTP/1.1\r\nConnection: Upgrade, HTTP2-Settings\r\n'
              '${rest}Upgrade: h2c\r\n\r\nhello$follow',
          'POST /echo HTTP/1.1\r\nConnection: HTTP2-Settings\r\n'
              '${rest}Upgrade: h2c\r\n\r\nhello$follow',
        ),
        (
          '${post}Upgrade: TLS/1.0\r\nCookie: c=1\r\nconnection:UPGRADE\r\n'
              'Transfer-Encoding: chunked\r\n\r\n$chunkedBody$follow',
          '${post}Upgrade: TLS/1.0\r\nCookie: c=1\r\n'
              'Transfer-Encoding: chunked\r\n\r\n$chunkedBody$follow',
        ),
        (
          'GET /a HTTP/1.1\nConnection: a, upgrade\n ,b\nX: 1\n'
              'Connection: keep-alive\nConnection: upgrade\n\n'
              'GET /b HTTP/1.1\r\nConnection: Upgrade\r\n\r\n$follow',
          'GET /a HTTP/1.1\nConnection: a, b\r\nX: 1\n'
              'Connection: keep-alive\n\n'
              'GET /b HTTP/1.1\r\n\r\n$follow',
        ),
      ]) {
        final cuts = [for (var at = 1; at < sent.length; at++) at];
        expect(handOn(sent, const []), handed);
        expect(handOn(sent, cuts), handed);
        for (final cut in cuts) {
          expect(handOn(sent, [cut]), handed, reason: 'cut at $cut');
          expect(handOn(sent, [cut, sent.length - 1]), handed);
        }
      }
      // To a WebSocket: handed on as it came, in any order.
      for (final sent in [
        'GET /ws HTTP/1.1\r\nConnection: keep-alive, Upgrade\r\nX: 1\r\n'
            'Upgrade: WebSocket\r\n\r\n\x81\x00',
        'GET /ws HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
            '\r\n\x81\x00',
      ]) {
        final cuts = [for (var at = 1; at < sent.length; at++) at];
        expect(handOn(sent, cuts), sent);
        for (final cut in cuts) {
          expect(handOn(sent, [cut]), sent, reason: 'cut at $cut');
        }
      }
      // Ambiguous framing is refused all the same.
      const refused =
          '${post}Connection: Upgrade\r\nUpgrade: h2c\r\n'
          'Transfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n';
      final whole = handOn('$refused$chunkedBody$follow', const []);
      expect(
        whole,
        '${post}Upgrade: h2c\r\nTransfer-Encoding: chunked\r\n'
        'Content-Length: 3\r\n$marker\r\n0\r\n\r\n',
      );
      for (var cut = 1; cut < refused.length; cut++) {
        expect(handOn('$refused$chunkedBody$follow', [cut]), whole);
      }
      // A head that ends nowhere: what was held back goes on.
      const open = 'GET /a HTTP/1.1\r\nConnection: Upgrade\r\nX: 1';
      expect(handOn(open, const [30]), open);
    });

    test('no more than 256 bytes are taken out of a head with upgrade', () {
      const line = 'Connection: upgrade\r\n';
      String head(int lines) =>
          'GET /a HTTP/1.1\r\n${line * lines}Upgrade: h2c\r\n\r\n';
      const most = 256 ~/ line.length;
      expect(handOn(head(most), const []), head(0));
      expect(handOn(head(most + 1), const []), head(most + 1));
      expect(
        handOn(head(most + 1), [
          for (var at = 1; at < head(most + 1).length; at++) at,
        ]),
        head(most + 1),
      );
      final one = 'GET /a HTTP/1.1\r\nConnection: ${'upgrade,' * 40}\r\n\r\n';
      expect(handOn(one, const []), one);
      // Not where a body would get lost: dart:io gives a request that asks for
      // an upgrade none.
      for (final (fields, body, end) in [
        ('Content-Length: 5\r\n', 'hello', ''),
        ('Transfer-Encoding: chunked\r\n', chunkedBody, '0\r\n\r\n'),
      ]) {
        final lines = 'GET /a HTTP/1.1\r\n$fields${line * (most + 1)}';
        final sent = '$lines\r\n$body$follow';
        expect(handOn(sent, const []), '$lines$marker\r\n$end');
        // One to a WebSocket stays as it came.
        final socket = '${lines}Upgrade: websocket\r\n\r\n$body';
        expect(handOn(socket, const []), socket);
        // And only that is one: dart:io asks for the whole word.
        for (final other in ['websocket-v2', 'websocket/13']) {
          final named = '${lines}Upgrade: $other\r\n';
          expect(
            handOn('$named\r\n$body$follow', const []),
            '$named$marker\r\n$end',
          );
          // With less to take out, that is done.
          expect(
            handOn(
              'GET /a HTTP/1.1\r\n$line${fields}Upgrade: $other\r\n\r\n'
              '$body$follow',
              const [],
            ),
            'GET /a HTTP/1.1\r\n${fields}Upgrade: $other\r\n\r\n$body$follow',
          );
        }
      }
      // The next head of the connection starts anew.
      expect(
        handOn('${head(most)}${head(most)}', const []),
        '${head(0)}${head(0)}',
      );
    });

    test('a head made of lines with upgrade costs no more than its length', () {
      // Nothing is taken out of such a line: ", " stands for each ",".
      final line = 'Connection:upgrade${',a' * 8}\r\n';
      final head = latin1.encode(
        'GET /a HTTP/1.1\r\n${line * (1024 * 1024 ~/ line.length)}',
      );
      final framing = RequestFraming();
      final taken = Stopwatch()..start();
      for (var at = 0; at < head.length; at += 16384) {
        framing.take(
          Uint8List.sublistView(head, at, min(at + 16384, head.length)),
        );
      }
      expect(taken.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('requests whose targets hold bytes past ASCII cost no more than '
        'their length', () {
      return expectLinear(256 * 1024, (size) {
        final one = utf8.encode('GET /é HTTP/1.1\r\n\r\n');
        final chunk = Uint8List.fromList([
          for (var i = size ~/ one.length; i > 0; i--) ...one,
        ]);
        return () => RequestFraming().take(chunk);
      });
    });

    test('bytes past ASCII in targets are escaped however they are cut', () {
      final sent = utf8.encode(
        'POST http://x/né?z=€ HTTP/1.1\r\ncontent-length: 2\r\n\r\né'
        'GET /ü HTTP/1.1 é\r\nx: é\r\n\r\n'
        'GET /é\\ HTTP/1.1\r\nhost: x\r\n\r\nGET / HTTP/1.1\r\n\r\n',
      );
      final handed = [
        ...utf8.encode(
          'POST http://x/n%C3%A9?z=%E2%82%AC HTTP/1.1\r\ncontent-length: 2\r\n\r\né'
          'GET /%C3%BC HTTP/1.1 é\r\nx: é\r\n\r\n'
          'GET /%C3%A9\\ HTTP/1.1\r\nhost: x\r\n'
          '${RequestFraming.marker}: host\r\n\r\n',
        ),
      ];
      List<int> take(List<List<int>> parts) {
        final framing = RequestFraming();
        return [
          for (final part in parts) ...?framing.take(Uint8List.fromList(part)),
          ...?framing.flush(),
        ];
      }

      expect(take([sent]), handed);
      expect(
        take([
          for (final byte in sent) [byte],
        ]),
        handed,
      );
      for (var cut = 1; cut < sent.length; cut++) {
        expect(
          take([sent.sublist(0, cut), sent.sublist(cut)]),
          handed,
          reason: '$cut',
        );
      }
    });

    test('a target is refused for a segment that Uri resolves, however it is '
        'written and cut', () {
      const parts = ['/', '.', '%2e', '%2E', '%', '2', 'e', 'a', ';', '?'];
      const seed = 135;
      final random = Random(seed);
      var refused = 0, served = 0;
      for (var round = 0; round < 20000; round++) {
        final target =
            '${random.nextInt(8) == 0 ? 'http://h' : ''}/'
            '${[for (var n = random.nextInt(9); n > 0; n--) parts[random.nextInt(parts.length)]].join()}';
        final path = target.split('?').first.replaceFirst('http://h', '');
        final expected = path
            .replaceAll(RegExp('%2e', caseSensitive: false), '.')
            .split('/')
            .any((segment) => segment == '.' || segment == '..');
        final head = 'GET $target HTTP/1.1\r\nHost: a\r\n\r\n';
        final handed = handOn(head, [random.nextInt(head.length + 1)]);
        expect(
          handed.contains('${RequestFraming.marker}: host\r\n'),
          expected,
          reason: 'seed $seed, round $round: $target',
        );
        expected ? refused++ : served++;
        // What is served, Uri reads as it was written, but for the case of
        // an escape and a `%` that begins none, which it escapes.
        if (!expected && Uri.tryParse(target) != null) {
          String plain(String text) =>
              text.toUpperCase().replaceAll('%25', '%').replaceAll('%2E', '.');
          expect(
            plain(Uri.parse('http://h$path').path),
            plain(path),
            reason: target,
          );
        }
      }
      // Neither side of the comparison stood empty.
      expect(refused, greaterThan(2000));
      expect(served, greaterThan(2000));
    });

    test('a head that is held back is not held without an end', () {
      final framing = RequestFraming();
      final line = latin1.encode('X-Long: ${'a' * 65000}\r\n');
      var handed = 0;
      framing.take(latin1.encode('GET /a HTTP/1.1\r\nConnection: Upgrade\r\n'));
      for (var sent = 0; sent < 1024 * 1024; sent += line.length) {
        handed += framing.take(line)?.length ?? 0;
      }
      expect(handed, greaterThan(1024 * 1024));
      expect(framing.take(line), isNull);
    });

    test('of a head with too many headers no more than it may have are handed '
        'on, and nothing comes after it', () {
      const head = 'POST /echo HTTP/1.1\r\n';
      final marked = '${RequestFraming.marker}: lines\r\n\r\n';
      for (final (lines, handed) in [
        ('Host: x\r\nA: 1\r\nB: 2\r\n', marked),
        ('Host: x\nA: 1\n folded: 1\nB: 2\n', marked),
        (
          'Host: x\r\nTransfer-Encoding: chunked\r\nB:\r\n',
          '${marked}0\r\n\r\n',
        ),
        ('Host: x\r\nContent-Length: 3\r\nB: 2\r\n', marked),
        ('Host: x\r\nHost: y\r\nB: 2\r\n', marked),
        ('Connection: Upgrade\r\nUpgrade: h2c\r\nB: 2\r\n', marked),
      ]) {
        final before = 'GET /a HTTP/1.1\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n';
        final stream = '$before$head${lines}D: 4\r\nE: 5\r\n\r\nabc$follow';
        for (final cuts in [
          const <int>[],
          for (var cut = 1; cut < stream.length; cut++) [cut],
          [for (var at = 1; at < stream.length; at++) at],
        ]) {
          expect(
            handOn(stream, cuts, maxHeaders: 3),
            '$before$head$lines$handed',
            reason: '$lines cut at $cuts',
          );
        }
      }
      // As many as it may have: handed on unchanged, also one that is
      // refused for another reason.
      final most = '${head}Host: x\r\nA: 1\r\nContent-Length: 3\r\n\r\nabc';
      expect(handOn('$most$most', const [], maxHeaders: 3), '$most$most');
      expect(
        handOn(
          '${head}Host: x\r\nHost: y\r\nA: 1\r\n\r\n',
          const [],
          maxHeaders: 3,
        ),
        '${head}Host: x\r\nHost: y\r\nA: 1\r\n'
        '${RequestFraming.marker}: host\r\n\r\n',
      );
      // Until it ends it is not refused: its client would not read that yet.
      const open = '${head}Host: x\r\nA: 1\r\nB: 2\r\n';
      expect(handOn('${open}D: 4\r\nE:', const [], maxHeaders: 3), open);
      // Unless a byte is wrong, or it is as long as dart:io lets none be.
      expect(
        handOn('${open}D: 4\r\nE\u0000: 5\r\n', const [], maxHeaders: 3),
        '$open$marked',
      );
      final long = 'D: ${'4' * 65000}\r\n';
      expect(
        handOn('$open${long * 17}', [
          for (var at = 60000; at < 17 * long.length; at += 60000) at,
        ], maxHeaders: 3),
        '$open$marked',
      );
      // Without a limit.
      final many = '$head${'A: 1\r\n' * 5000}\r\n';
      expect(handOn(many, const []), many);
    });

    test('fails closed where dart:io fails: nothing after that byte is '
        'handed on', () {
      for (final (label, first) in failsInDartIo) {
        final stream = '$first$ambiguous$follow';
        final handed = handOn(stream, const []);
        expect(stream, startsWith(handed), reason: label);
        expect(handed, isNot(contains(RequestFraming.marker)), reason: label);
        // Up to the byte dart:io fails on, or the end of the head it
        // refuses: the ambiguous request is never handed on.
        expect(handed.length, lessThanOrEqualTo(first.length), reason: label);
        for (var cut = 1; cut < stream.length; cut++) {
          expect(handOn(stream, [cut]), handed, reason: '$label, cut $cut');
        }
      }
      // A CR without its LF, in a line or a chunk size: up to that CR and
      // the byte after it.
      expect(
        handOn('${post}X-A: b\rc\r\n\r\n$follow', const []),
        '${post}X-A: b\rc',
      );
      expect(handOn('GET / HTTP/1.1\rX$follow', const []), 'GET / HTTP/1.1\rX');
      expect(
        handOn(
          '${post}Transfer-Encoding: chunked\r\n\r\n5\rhello$follow',
          const [],
        ),
        '${post}Transfer-Encoding: chunked\r\n\r\n5\rh',
      );
      expect(
        handOn(
          '${post}Transfer-Encoding: chunked\r\n\r\nzz\r\n$follow',
          const [],
        ),
        '${post}Transfer-Encoding: chunked\r\n\r\nz',
      );
    });
  });
}

/// Where [body], chunks as of a request, leaves the form of RFC 9112 §7.1
/// with lines of 1 KiB at most, or -1.
int _oddChunkByte(String body) {
  /// Where the CRLF at [at] is none, or -1.
  int oddEnd(int at) => body.startsWith('\r\n', at)
      ? -1
      : at + (body.startsWith('\r', at) ? 1 : 0);

  final line = RegExp(r'([\da-fA-F]*)(?:;[\t -~\x80-\xff]*)?');
  var at = 0;
  while (true) {
    final read = line.matchAsPrefix(body, at)!;
    if (read[1]!.isEmpty) {
      return at;
    }
    if (read[0]!.length > 1024) {
      return at + 1024;
    }
    final size = int.parse(
      read[1]!.substring(max(read[1]!.length - 8, 0)),
      radix: 16,
    );
    for (final end in [read.end, read.end + 2 + size]) {
      if (oddEnd(end) case final odd when odd >= 0) {
        return odd;
      }
    }
    if (size == 0) {
      return -1;
    }
    at = read.end + 2 + size + 2;
  }
}
