import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the ingress fast paths (#445) must keep: the headers of a real
/// dart:io request copied whole and apart from it, header names checked
/// still for headers that do not come from dart:io's parser, and route
/// parameters fresh per lookup, unmodifiable on the request, and free of
/// what a rejected candidate captured.
void main() {
  group('Headers.fromHttpHeaders', () {
    Future<HttpHeaders> received(Map<String, List<String>> sent) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final got = server.first.then((request) {
        request.response.close();
        return request.headers;
      });
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.get('127.0.0.1', server.port, '/');
      sent.forEach((name, values) {
        for (final value in values) {
          request.headers.add(name, value);
        }
      });
      await (await request.close()).drain<void>();
      return got;
    }

    test('copies every name and value of a real request', () async {
      final io = await received({
        'X-Trace': ['a'],
        'Accept': ['text/html', 'application/json'],
        'x-empty': [''],
      });
      final headers = Headers.fromHttpHeaders(io);
      expect(headers.all('x-trace'), ['a']);
      expect(headers.first('X-Trace'), 'a');
      // As dart:io holds them (its client sends one line for the two).
      expect(headers.all('accept'), io['accept']);
      expect(headers.all('accept').join(', '), 'text/html, application/json');
      expect(headers.first('x-empty'), '');
      expect(headers.has('host'), isTrue);
      final names = <String>[];
      io.forEach((name, _) => names.add(name));
      expect(headers.names.toSet(), names.toSet());
    });

    test('the copy is apart from the dart:io headers', () async {
      final io = await received({
        'X-Trace': ['a'],
      });
      final headers = Headers.fromHttpHeaders(io)..add('x-trace', 'b');
      expect(headers.all('x-trace'), ['a', 'b']);
      expect(io['x-trace'], ['a']);
      final again = Headers.fromHttpHeaders(io);
      expect(again.all('x-trace'), ['a']);
    });

    test('headers from elsewhere are still checked', () {
      expect(
        () => Headers.fromHttpHeaders(
          _FakeHeaders({
            'bad name': ['x'],
          }),
        ),
        throwsArgumentError,
      );
      for (final value in ['a\r\nX-Injected: 1', 'a\nb', 'a\u0000b']) {
        expect(
          () => Headers.fromHttpHeaders(
            _FakeHeaders({
              'x-ok': [value],
            }),
          ),
          throwsArgumentError,
          reason: value,
        );
      }
      // A name not in lower case is stored in lower case.
      final mixed = Headers.fromHttpHeaders(
        _FakeHeaders({
          'X-Mixed': ['v'],
        }),
      );
      expect(mixed.names, ['x-mixed']);
      expect(mixed.first('x-mixed'), 'v');
      // The values of one name, spread over two entries, are kept together.
      final split = Headers.fromHttpHeaders(
        _FakeHeaders({
          'X-Two': ['1'],
          'x-two': ['2'],
        }),
      );
      expect(split.all('x-two'), ['1', '2']);
    });

    test('a name with no value is left out, as dart:io leaves it', () {
      final headers = Headers.fromHttpHeaders(
        _FakeHeaders({
          'access-control-request-method': [],
          'X-Empty': [],
          'x-kept': ['1'],
        }),
      );
      expect(headers.has('access-control-request-method'), isFalse);
      expect(headers.first('access-control-request-method'), isNull);
      expect(headers.has('x-empty'), isFalse);
      expect(headers.names, ['x-kept']);
      // An empty entry beside one with values adds nothing.
      final split = Headers.fromHttpHeaders(
        _FakeHeaders({
          'X-Two': [],
          'x-two': ['2'],
        }),
      );
      expect(split.all('x-two'), ['2']);
    });
  });

  group('RadixTree.lookup with a predicate of its own', () {
    test('the predicate gets a copy: one it keeps and clears later, or '
        'changes, does not touch the match', () {
      final tree = RadixTree<String>()
        ..insert('/a/{x}', 'x')
        ..insert('/a/{y}', 'y');
      final kept = <Map<String, String>>[];
      final match = tree.lookup(
        '/a/1',
        accept: (value, params) {
          kept.add(params);
          if (value == 'x') {
            params['x'] = 'changed';
            return false;
          }
          params['extra'] = 'added';
          return true;
        },
      )!;
      expect(match.value, 'y');
      expect(match.params, {'y': '1'});
      for (final params in kept) {
        params.clear();
      }
      expect(match.params, {'y': '1'});
      expect(kept, hasLength(2));
      expect(identical(kept.first, kept.last), isFalse);
    });

    test('without a predicate the match is the same', () {
      final tree = RadixTree<String>()..insert('/a/{x}', 'x');
      expect(tree.lookup('/a/1')!.params, {'x': '1'});
    });
  });

  group('route parameters', () {
    final router = Router()
      ..get('/a/{x}/b', (_) => null)
      ..get('/a/{y}/c', (_) => null)
      ..get('/n/{id}', (_) => null).whereNumber('id')
      ..get('/n/{slug}', (_) => null)
      ..get('/files/{name}', (_) => null)
      ..compile(MiddlewareRegistry());

    test('a rejected branch leaves nothing behind', () {
      expect(router.lookup('GET', '/a/1/c')!.params, {'y': '1'});
      expect(router.lookup('GET', '/n/abc')!.params, {'slug': 'abc'});
      expect(router.lookup('GET', '/n/42')!.params, {'id': '42'});
    });

    test('each lookup has its own map', () {
      final first = router.lookup('GET', '/a/1/b')!;
      final second = router.lookup('GET', '/a/2/b')!;
      expect(first.params, {'x': '1'});
      expect(second.params, {'x': '2'});
      expect(identical(first.params, second.params), isFalse);
    });

    test('segments are decoded only when they hold an escape', () {
      expect(router.lookup('GET', '/files/a%20b')!.params, {'name': 'a b'});
      expect(router.lookup('GET', '/files/a+b')!.params, {'name': 'a+b'});
      expect(router.lookup('GET', '/files/100%')!.params, {'name': '100%'});
      expect(router.lookup('GET', '/files/%FF')!.params, {'name': '%FF'});
      expect(RadixTree.splitPath('//a//b/'), ['a', 'b']);
      expect(RadixTree.splitPath('/'), isEmpty);
      expect(RadixTree.splitPath(''), isEmpty);
      expect(RadixTree.splitPath('a/b'), ['a', 'b']);
    });

    test('the request holds them unmodifiable', () {
      final match = router.lookup('GET', '/a/1/b')!;
      final request = Request.fake(path: '/a/1/b')
        ..bindRoute(match.value, match.params);
      expect(request.routeParams, {'x': '1'});
      expect(() => request.routeParams['x'] = '2', throwsUnsupportedError);
      // The kernel's own binding: a view, as unmodifiable.
      final kernel = Request.fake(path: '/a/1/b')
        ..bindMatchedRoute(match.value, match.params);
      expect(kernel.routeParams, {'x': '1'});
      expect(() => kernel.routeParams['x'] = '2', throwsUnsupportedError);
      expect(() => kernel.routeParams.clear(), throwsUnsupportedError);
    });

    test('a domain route takes the host parameters first', () {
      final domains = Router()
        ..get('/p/{id}', (_) => null).domain('{tenant}.example.test')
        ..compile(MiddlewareRegistry());
      final match = domains.lookup('GET', '/p/7', host: 'acme.example.test')!;
      expect(match.params, {'tenant': 'acme', 'id': '7'});
      expect(match.params.keys, ['tenant', 'id']);
      expect(domains.lookup('GET', '/p/7'), isNull);
    });
  });
}

/// HttpHeaders that dart:io's parser did not produce.
final class _FakeHeaders implements HttpHeaders {
  _FakeHeaders(this._values);
  final Map<String, List<String>> _values;

  @override
  void forEach(void Function(String name, List<String> values) action) =>
      _values.forEach(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
