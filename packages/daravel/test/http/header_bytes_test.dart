import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Header values that are not ASCII, and those no answer can carry, however
/// they got into it: the client always gets an answer. Laravel's go out as
/// UTF-8.
void main() {
  late ServerEngine engine;
  late FutureOr<Response> Function(Request request) handler;
  late List<Object> reported;

  setUp(() async {
    reported = [];
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withExceptions(
          (exceptions) =>
              exceptions.report<Object>((error, _, _) => reported.add(error)),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) =>
              router.get('/', (Request request) => handler(request)),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// The status and the values of the header [name], a character a byte.
  Future<List<Object>> ask(
    String name,
    FutureOr<Response> Function(Request request) answer,
  ) async {
    handler = answer;
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.write(
      'GET / HTTP/1.1\r\nhost: x\r\naccept: application/json\r\n'
      'connection: close\r\n\r\n',
    );
    final all = BytesBuilder(copy: false);
    await socket.forEach(all.add).timeout(const Duration(seconds: 30));
    final text = latin1.decode(all.takeBytes());
    expect(text, startsWith('HTTP/1.1 '), reason: 'no answer');
    final lines = text.split('\r\n\r\n').first.split('\r\n');
    return [
      int.parse(lines.first.split(' ')[1]),
      for (final line in lines.skip(1))
        if (line.toLowerCase().startsWith('$name: '))
          line.substring(name.length + 2),
    ];
  }

  String bytes(String text) => latin1.decode(utf8.encode(text));

  for (final text in const ['€', 'Łódź', 'é', '😀', 'ĊčĀ']) {
    test('$text goes out as UTF-8 in any answer', () async {
      final utf = bytes(text);
      final file = File(
        '${Directory.systemTemp.createTempSync('header').path}/a.txt',
      )..writeAsStringSync('a');
      addTearDown(() => file.parent.deleteSync(recursive: true));
      final named = {'x-name': text};
      final answers = <String, FutureOr<Response> Function(Request request)>{
        'text': (_) => Response.text('a', headers: named),
        'none': (_) => Response.noContent(headers: named),
        '304': (_) => Response(status: 304, headers: Headers(named)),
        'file': (_) => Response.file(file.path, headers: named),
        'events': (_) => Response.sse(const Stream.empty(), headers: named),
        'stream': (_) => Response.stream(
          Stream.value(const [65]),
          contentType: 'text/plain',
          headers: named,
        ),
        'exception': (_) => throw HttpException(418, 'tea', headers: named),
        'a list handed out': (_) {
          final response = Response.text('a').withHeader('x-name', 'b');
          response.headers.entries
                  .firstWhere((entry) => entry.key == 'x-name')
                  .value[0] =
              text;
          return response;
        },
      };
      for (final MapEntry(key: what, value: answer) in answers.entries) {
        final [_, ...values] = await ask('x-name', answer);
        expect(values, [utf], reason: what);
      }
      expect(
        await ask(
          'set-cookie',
          (_) =>
              Response.text('a')
                  .withCookie('c', 'v', path: '/$text')
                  .withCookie(text, text),
        ),
        [
          200,
          'c=v; path=/$utf; httponly; samesite=lax',
          '$utf=${Uri.encodeComponent(text)}; path=/; httponly; samesite=lax',
        ],
      );
      expect(
        await ask(
          'content-type',
          (_) => Response.bytes(const [65], contentType: 'text/plain; x=$text'),
        ),
        [200, 'text/plain; x=$utf'],
      );
      expect(reported.whereType<ArgumentError>(), isEmpty);
    });
  }

  test(
    'the other headers that hold an URL are encoded as Location is',
    () async {
      for (final name in [
        'content-location',
        'hx-location',
        'hx-push-url',
        'hx-redirect',
        'hx-replace-url',
        'x-inertia-location',
      ]) {
        expect(
          await ask(
            name,
            (_) => Response.html('')..headers.set(name, '/é?q=€ a%20'),
          ),
          [200, '/%C3%A9?q=%E2%82%AC a%20'],
          reason: name,
        );
      }
      expect(
        await ask(
          'refresh',
          (_) => Response.html('')..headers.set('refresh', '3;url=/é'),
        ),
        [200, '3;url=/%C3%A9'],
      );
      // No URL: the text itself, as before.
      expect(
        await ask(
          'x-name',
          (_) => Response.html('')..headers.set('x-name', 'é'),
        ),
        [200, latin1.decode(utf8.encode('é'))],
      );
    },
  );

  test('HX-Location with JSON stays the same JSON, in ASCII', () async {
    const value = '{"path":"/é","target":"#ü","values":{"a":"😀 €"}}';
    final [status, sent] = await ask(
      'hx-location',
      (_) => Response.html('')..headers.set('hx-location', value),
    );
    expect(status, 200);
    expect(sent, matches(r'^[\x20-\x7e]+$'));
    expect(jsonDecode(sent as String), jsonDecode(value));
  });

  test(
    'Location: what is not ASCII is percent-encoded, the rest stays',
    () async {
      Future<List<Object>> to(String location) async => (await ask(
        'location',
        (_) => Response.redirect(location),
      )).sublist(1);
      expect(await to('/€'), ['/%E2%82%AC']);
      expect(await to('/é'), ['/%C3%A9']);
      expect(await to('/a%20b%zz/ü?q=[ł]&r=%C3%A9#ñ'), [
        '/a%20b%zz/%C3%BC?q=[%C5%82]&r=%C3%A9#%C3%B1',
      ]);
      expect(await to('/plain?a=b|c'), ['/plain?a=b|c']);
      // The bytes of UTF-8, as a request or an upstream brings them.
      expect(await to(bytes('/é')), ['/%C3%A9']);
      expect(
        await ask('location', (_) => Response.created(1, location: '/€')),
        [201, '/%E2%82%AC'],
      );
    },
  );

  test('the bytes of UTF-8 are not encoded a second time', () async {
    expect(
      await ask(
        'x-name',
        (_) => Response.text('a').withHeader('X-Name', bytes('Łódź')),
      ),
      [200, bytes('Łódź')],
    );
  });

  test(
    'a control character: the error page, and the error is reported',
    () async {
      for (final answer in <Response Function(Request request)>[
        (_) => Response.text('a').withHeader('X-Name', 'a\x01b'),
        (_) => Response.redirect('/a\x1bb'),
        (_) =>
            Response.sse(const Stream.empty(), headers: {'x-name': 'a\x01b'}),
        (_) =>
            throw const HttpException(418, 'tea', headers: {'x-name': '\x02'}),
        (_) {
          final response = Response.text('a').withHeader('x-name', 'b');
          response.headers.entries.last.value[0] = 'a\nb: c';
          return response;
        },
      ]) {
        reported.clear();
        expect(await ask('x-name', answer), [500]);
        expect(reported.whereType<ArgumentError>(), hasLength(1));
      }
      expect(
        await ask(
          'x-name',
          (_) => Response.text('a').withHeader('x-name', 'a\tb'),
        ),
        [200, 'a\tb'],
      );
    },
  );
}
