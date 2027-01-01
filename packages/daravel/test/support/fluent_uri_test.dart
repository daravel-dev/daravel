import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Illuminate\Support\Uri`, compared with its behaviour in 13.x.
void main() {
  const url = 'https://ana:pw@example.com:8080/a/b?x=1&y=2#top';

  test('reads the parts', () {
    final uri = DaravelUri.of(url);
    expect(uri.scheme, 'https');
    expect(uri.host, 'example.com');
    expect(uri.port, 8080);
    expect(uri.user, 'ana');
    expect(uri.path, 'a/b');
    expect(uri.pathSegments, ['a', 'b']);
    expect(uri.fragment, 'top');
    expect(uri.query, {'x': '1', 'y': '2'});
  });

  test('the root path is a slash, with no segments', () {
    final uri = DaravelUri.of('https://example.com');
    expect(uri.path, '/');
    expect(uri.pathSegments, isEmpty);
  });

  test('values are immutable: each change is a new one', () {
    final uri = DaravelUri.of(url);
    uri.withHost('other.test');
    expect(uri.host, 'example.com');
  });

  test('with the parts', () {
    final uri = DaravelUri.of('http://example.com/a')
        .withScheme('https')
        .withHost('other.test')
        .withPort(444)
        .withPath('b/c')
        .withFragment('end');
    expect('$uri', 'https://other.test:444/b/c#end');
    expect('${uri.withoutFragment().withPort(null)}', 'https://other.test/b/c');
  });

  group('query', () {
    test('withQuery merges', () {
      expect(
        '${DaravelUri.of('http://e.test/?a=1').withQuery({'b': 2})}',
        'http://e.test/?a=1&b=2',
      );
      expect(
        '${DaravelUri.of('http://e.test/?a=1').withQuery({'a': 2})}',
        'http://e.test/?a=2',
      );
    });

    test('merge off replaces', () {
      final uri = DaravelUri.of('http://e.test/?a=1');
      expect('${uri.withQuery({'b': 2}, merge: false)}', 'http://e.test/?b=2');
      expect('${uri.replaceQuery({'c': 3})}', 'http://e.test/?c=3');
    });

    test('withQueryIfMissing keeps what is there', () {
      final uri = DaravelUri.of('http://e.test/?a=1')
          .withQueryIfMissing({'a': 9, 'b': 2});
      expect(uri.query, {'a': '1', 'b': '2'});
    });

    test('withoutQuery', () {
      final uri = DaravelUri.of('http://e.test/?a=1&b=2&c=3');
      expect('${uri.withoutQuery('a')}', 'http://e.test/?b=2&c=3');
      expect('${uri.withoutQuery(['a', 'b'])}', 'http://e.test/?c=3');
      expect('${uri.withoutQuery(['a', 'b', 'c'])}', 'http://e.test/');
    });

    test('withoutQuery takes what a key with dots names, as withQuery', () {
      final uri = DaravelUri.of('http://e.test/').withQuery({
        'filter.status': 'open',
        'filter.by': 'me',
        'ids': [7, 8],
      });
      expect(uri.withoutQuery('filter.status').query, {
        'filter': {'by': 'me'},
        'ids': ['7', '8'],
      });
      expect(
        uri.withoutQuery(['filter.status', 'filter.by', 'ids']).query,
        isEmpty,
      );
      expect(uri.withoutQuery('ids.0').query['ids'], {'1': '8'});
      final deep = DaravelUri.of('http://e.test/').withQuery({
        'rows': [
          [7, 8],
          {'by': 'me', 'at': 9},
        ],
      });
      expect(deep.withoutQuery('rows.0.1').query['rows'], [
        ['7'],
        {'by': 'me', 'at': '9'},
      ]);
      expect(deep.withoutQuery('rows.1.at').query['rows'], [
        ['7', '8'],
        {'by': 'me'},
      ]);
      for (final none in ['filter.none', 'none.status', 'ids.9', 'ids.0.x']) {
        expect(uri.withoutQuery(none).query, uri.query, reason: none);
      }
    });

    test('pushOntoQuery onto a list, a value and nothing', () {
      final list = DaravelUri.of('http://e.test/?t[]=a');
      expect(list.pushOntoQuery('t', 'b').query['t'], ['a', 'b']);
      expect(list.pushOntoQuery('t', 'a').query['t'], ['a'], reason: 'unique');
      final value = DaravelUri.of('http://e.test/?t=a');
      expect(value.pushOntoQuery('t', 'b').query['t'], ['a', 'b']);
      final none = DaravelUri.of('http://e.test/');
      expect(none.pushOntoQuery('t', ['a', 'b']).query['t'], ['a', 'b']);
    });

    // What Laravel 12.75 answers, brackets not escaped.
    for (final (query, key, value, expected)
        in <(String, String, Object?, String)>[
          ('', 'b', {'k': 'v'}, 'b[k]=v'),
          ('b[]=1', 'b', {'k': 'v'}, 'b[0]=1&b[1]=v'),
          ('b=1', 'b', {'k': 'v'}, 'b[0]=1&b[k]=v'),
          ('b[a]=1', 'b', 'x', 'b[a]=1&b[0]=x'),
          ('b[a]=1&b[5]=2', 'b', ['x'], 'b[a]=1&b[0]=2&b[1]=x'),
          ('b[a]=1', 'b', {'a': 2}, 'b[a]=2'),
          ('f[a]=1', 'f.a', 2, 'f[a][0]=1&f[a][1]=2'),
          ('b[]=1', 'b', 1, 'b[0]=1'),
          ('b=1', 'b', null, 'b[0]=1'),
          ('', 'b', null, ''),
        ]) {
      test('pushOntoQuery $value onto $key of "$query"', () {
        final uri = DaravelUri.of('/?$query').pushOntoQuery(key, value);
        expect(uri.decode(), '/${expected.isEmpty ? '' : '?'}$expected');
      });
    }

    test('nested values use brackets, escaped like http_build_query', () {
      final uri = DaravelUri.of('http://e.test/').withQuery({
        'f': {'a': 1},
        'l': ['x', 'y z'],
      });
      expect('$uri', 'http://e.test/?f%5Ba%5D=1&l%5B0%5D=x&l%5B1%5D=y%20z');
    });

    test('decode leaves a path with the same text alone', () {
      final uri = DaravelUri.of('http://e.test/a%20b?a%20b');
      expect(uri.decode(), 'http://e.test/a%20b?a b');
    });

    test('decode shows the brackets again', () {
      final uri = DaravelUri.of('http://e.test/').withQuery({
        'l': ['y z'],
      });
      expect(uri.decode(), 'http://e.test/?l[0]=y z');
    });
  });

  test('isEmpty', () {
    expect(DaravelUri.of('').isEmpty, isTrue);
    expect(DaravelUri.of('/a').isEmpty, isFalse);
  });

  test('redirect', () {
    final response = DaravelUri.of('/next').redirect();
    expect(response.status, 302);
    expect(response.headers.first('location'), '/next');
  });

  test('withQueryIfMissing reaches with dots, as withQuery does', () {
    final uri = DaravelUri.of('http://e.test/?filter[status]=open');
    expect(
      uri.withQueryIfMissing({
        'filter.status': 'closed',
        'filter.owner': 'me',
      }).query,
      {
        'filter': {'status': 'open', 'owner': 'me'},
      },
    );
  });
}
