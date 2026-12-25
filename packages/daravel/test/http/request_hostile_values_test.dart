import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../http/support/engine.dart';

/// Values any client can put in a URL or a body, which used to end in a 500:
/// a number that has no integer (#562) and bytes that are not UTF-8 (#563).
void main() {
  // U+FFFD, what a byte that is not UTF-8 is read as.
  final replacement = String.fromCharCode(0xFFFD);

  group('a number that is not finite is not an integer', () {
    const notFinite = ['NaN', 'Infinity', '-Infinity', '1e999', '-1e999'];

    for (final text in notFinite) {
      test('"$text" is the fallback, as text that is not a number', () async {
        final request = Request.fake(path: '/items', query: {'page': text});
        expect(request.queryInt('page', 1), 1);
        expect(request.queryInt('page'), 0);
        expect(await request.integer('page', 1), 1);
        expect(await request.integer('page'), 0);
        expect(await request.input<int>('page', 1), 1);
        expect(await request.input<int?>('page'), isNull);
      });
    }

    test('a text that is not a number is the fallback for each kind', () async {
      for (final text in [
        'NaN',
        '-NaN',
        'Infinity',
        '-Infinity',
        '0x1A',
        'x',
      ]) {
        final request = Request.fake(path: '/items', query: {'v': text});
        expect(request.queryDouble('v', 1.5), 1.5, reason: text);
        expect(request.queryInt('v', 1), 1, reason: text);
        expect(await request.float('v', 1.5), 1.5, reason: text);
        expect(await request.float('v'), 0, reason: text);
        expect(await request.integer('v', 1), 1, reason: text);
        expect(await request.input<double>('v'), isNull, reason: text);
        expect(await request.input<num>('v', 2), 2, reason: text);
        expect(await request.input<int>('v'), isNull, reason: text);
        expect(request.inputSync<num?>('v'), isNull, reason: text);

        final route = Request.fake()
          ..bindRoute(Router().get('/items/{id}', (_) => ''), {'id': text});
        expect(
          () => route.param<double>('id'),
          throwsA(isA<NotFoundHttpException>()),
        );
        expect(
          () => route.param<int>('id'),
          throwsA(isA<NotFoundHttpException>()),
        );
      }
    });

    test('a finite number converts as before', () async {
      final request = Request.fake(
        path: '/items',
        query: const {'a': '2.9', 'b': '1e3', 'c': '-7.5', 'd': '1e30'},
      );
      expect(request.queryInt('a'), 2);
      expect(request.queryInt('b'), 1000);
      expect(request.queryInt('c'), -7);
      expect(await request.integer('b'), 1000);
      // Past the range of an integer: the nearest one, not an error.
      expect(request.queryInt('d'), 9223372036854775807);
    });

    test('a route that reads such a page answers, not 500', () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing'})
          .withRouting(
            api: (router) {
              router
                ..get(
                  '/q',
                  (Request request) => {'page': request.queryInt('page', 1)},
                )
                ..get(
                  '/i',
                  (Request request) async => {
                    'page': await request.integer('page', 1),
                  },
                );
            },
            apiPrefix: '',
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final client = TestClient(app);
      for (final text in notFinite) {
        for (final path in const ['/q', '/i']) {
          (await client.get('$path?page=$text'))
            ..assertOk()
            ..assertJsonPath('page', 1);
        }
      }
    });
  });

  group('bytes that are not UTF-8', () {
    test('in a query string are read as U+FFFD, and the pair is kept', () {
      expect(parseQueryString('q=%FF'), {'q': replacement});
      expect(parseQueryString('q=%C3%28&page=2'), {
        'q': '$replacement(',
        'page': '2',
      });
      expect(parseQueryString('%FF=1'), {replacement: '1'});
      expect(parseQueryString('q=a%FFb'), {'q': 'a${replacement}b'});
    });

    test('a character that is not percent-encoded is kept, as PHP keeps '
        'it', () {
      expect(parseQueryString('name=café'), {'name': 'café'});
      expect(parseQueryString('name=café+au+lait&x=%31'), {
        'name': 'café au lait',
        'x': '1',
      });
      expect(parseQueryString('caf%C3%A9é=1'), {'caféé': '1'});
      // Outside the Basic Multilingual Plane: two code units, one character.
      final grin = String.fromCharCodes([0x1F600]);
      expect(parseQueryString('e=$grin+1'), {'e': '$grin 1'});
    });

    test('ASCII components decode as Uri.decodeQueryComponent decodes '
        'them, and what it refuses is dropped or read with U+FFFD', () {
      const alphabet = 'ab%+0189cfCFgGzZ %%%';
      final random = Random(20261204);
      var same = 0;
      var dropped = 0;
      var replaced = 0;
      for (var i = 0; i < 20000; i++) {
        final component = String.fromCharCodes([
          for (var n = random.nextInt(13); n > 0; n--)
            alphabet.codeUnitAt(random.nextInt(alphabet.length)),
        ]);
        final parsed = parseQueryString('k=$component');
        try {
          final expected = Uri.decodeQueryComponent(component);
          expect(parsed, {'k': expected}, reason: '"$component"');
          same++;
        } on ArgumentError {
          expect(parsed, isEmpty, reason: '"$component"');
          dropped++;
        } on FormatException {
          expect(parsed.keys, ['k'], reason: '"$component"');
          expect(parsed['k'], contains(replacement), reason: '"$component"');
          replaced++;
        }
      }
      // Each kind was met, so each branch was compared.
      expect(same, greaterThan(1000));
      expect(dropped, greaterThan(1000));
      expect(replaced, greaterThan(100));
    });

    test('request.query and queryMulti read them the same way, and a '
        'well-formed query as Uri does', () {
      final request = Request.fake(path: '/q?q=%FF&x=1&x=2&bad=%zz&e');
      // A percent sign that starts no escape is kept as it is: a parsed
      // URI holds it escaped.
      expect(request.query, {
        'q': replacement,
        'x': '2',
        'bad': '%zz',
        'e': '',
      });
      expect(request.queryMulti, {
        'q': [replacement],
        'x': ['1', '2'],
        'bad': ['%zz'],
        'e': [''],
      });
      for (final query in const [
        'a=1&b=two+words&c=caf%C3%A9',
        'a=1&a=2&a=3',
        'k=&=v&plain',
        'a%5B%5D=1&a%5B%5D=2',
        '',
      ]) {
        final wellFormed = Request.fake(path: '/q?$query');
        expect(wellFormed.query, wellFormed.uri.queryParameters, reason: query);
        expect(
          wellFormed.queryMulti,
          wellFormed.uri.queryParametersAll,
          reason: query,
        );
      }
    });

    test('request.query and queryMulti equal those of Uri for generated '
        'queries, and never throw where Uri does', () {
      const tokens = ['a', 'b', '=', '&', '+', '%20', '%C3%A9', '%FF', 'x'];
      final random = Random(561);
      var same = 0;
      var lenient = 0;
      for (var i = 0; i < 5000; i++) {
        final query = [
          for (var n = random.nextInt(10); n > 0; n--)
            tokens[random.nextInt(tokens.length)],
        ].join();
        final request = Request.fake(path: '/q?$query');
        final Map<String, String> single;
        final Map<String, List<String>> all;
        try {
          single = request.uri.queryParameters;
          all = request.uri.queryParametersAll;
        } on FormatException {
          // Bytes that are not UTF-8: Uri throws, the request does not.
          expect(request.query, isA<Map<String, String>>(), reason: query);
          expect(request.queryMulti, isNotNull, reason: query);
          lenient++;
          continue;
        }
        expect(request.query, single, reason: query);
        expect(request.queryMulti, all, reason: query);
        same++;
      }
      expect(same, greaterThan(1000));
      expect(lenient, greaterThan(500));
    });

    test('a signed URL with such a query is not valid, and is not an '
        'error', () {
      final signer = UrlSigner(List<int>.filled(32, 7));
      expect(signer.verify(Uri.parse('/x?x=%FF&signature=abc')), isFalse);
      expect(signer.verify(Uri.parse('/x?signature=%FF')), isFalse);
      final signed = signer.sign('/x?a=1');
      expect(signer.verify(Uri.parse(signed)), isTrue);
    });

    test('valid input reads as before', () {
      expect(parseQueryString('q=caf%C3%A9&n=a+b'), {'q': 'café', 'n': 'a b'});
      // A pair with a malformed percent-encoding is still left out.
      expect(parseQueryString('a=%zz&b=1'), {'b': '1'});
      expect(parseQueryString('a=%&b=1'), {'b': '1'});
    });

    test('a route that reads such a query answers, not 500', () async {
      if (dartIoOnly(
            'relic_native refuses a target whose escapes are not UTF-8 (400)',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing'})
          .withRouting(
            api: (router) {
              router
                ..get(
                  '/q',
                  (Request request) => {'q': request.queryString('q')},
                )
                ..get(
                  '/users/{id}',
                  (Request request) => {'id': request.routeParams['id']},
                );
            },
            apiPrefix: '',
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final client = TestClient(app);
      (await client.get('/q?q=%FF'))
        ..assertOk()
        ..assertJsonPath('q', replacement);
      (await client.get('/q?q=%C3%28'))
        ..assertOk()
        ..assertJsonPath('q', '$replacement(');
      // A route parameter that is not UTF-8: the segment as it was sent.
      (await client.get('/users/%FF'))
        ..assertOk()
        ..assertJsonPath('id', '%FF');
    });
  });
}
