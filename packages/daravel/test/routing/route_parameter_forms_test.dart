import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The parameter forms a route path can hold, and which of them a URL can
/// leave out: what `dartisan names:sync` makes required or optional in
/// `Routes.*`.
void main() {
  late Router router;

  setUp(() {
    router = Router()
      ..get('/posts/{post}', (_) => null).name('posts.show')
      ..get('/users/:id', (_) => null).name('users.show')
      ..get('/blog/{post:slug}', (_) => null).name('blog.show')
      ..get('/pages/{slug?}', (_) => null).name('pages.show')
      ..get('/files/{path*}', (_) => null).name('files.show')
      ..get('/assets/*path', (_) => null).name('assets.show');
    router.compile(MiddlewareRegistry());
  });

  test('{post}, :id and {post:slug} are one segment, named without the '
      'column', () {
    expect(router.lookup('GET', '/posts/7')!.params, {'post': '7'});
    expect(router.lookup('GET', '/users/7')!.params, {'id': '7'});
    expect(router.lookup('GET', '/blog/hello')!.params, {'post': 'hello'});
    expect(router.url('blog.show', params: {'post': 'hello'}), '/blog/hello');
    expect(router.url('users.show', params: {'id': 7}), '/users/7');
  });

  test('{slug?} can be left out, in matching and in a URL', () {
    expect(router.lookup('GET', '/pages')!.value.routeName, 'pages.show');
    expect(router.url('pages.show'), '/pages');
    expect(router.url('pages.show', params: {'slug': 'about'}), '/pages/about');
  });

  test('a wildcard cannot be empty: no match, and a URL needs a value', () {
    for (final (prefix, name) in [
      ('/files', 'files.show'),
      ('/assets', 'assets.show'),
    ]) {
      expect(router.lookup('GET', prefix), isNull, reason: prefix);
      expect(router.lookup('GET', '$prefix/'), isNull, reason: '$prefix/');
      expect(
        () => router.url(name),
        throwsA(isA<ArgumentError>()),
        reason: name,
      );
      expect(router.lookup('GET', '$prefix/a/b')!.params, {'path': 'a/b'});
      expect(router.url(name, params: {'path': 'a/b c'}), '$prefix/a/b%20c');
    }
  });

  group('a URL carries the value to the route', () {
    test('an empty value is a missing one', () {
      for (final (name, param) in [
        ('posts.show', 'post'),
        ('users.show', 'id'),
        ('blog.show', 'post'),
        ('files.show', 'path'),
        ('assets.show', 'path'),
      ]) {
        expect(
          () => router.url(name, params: {param: ''}),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              'Missing required parameter [$param] for route [$name].',
            ),
          ),
          reason: name,
        );
      }
      expect(
        () => router.url('files.show', params: {'path': '//'}),
        throwsArgumentError,
      );
      expect(router.url('pages.show', params: {'slug': ''}), '/pages');
    });

    test('an empty value gets the default of the route', () {
      final router = Router()
        ..get(
          '/archive/{year}',
          (_) => null,
        ).defaults({'year': 2026}).name('archive')
        ..compile(MiddlewareRegistry());
      expect(router.url('archive', params: {'year': ''}), '/archive/2026');
      expect(router.url('archive', params: {'year': 2025}), '/archive/2025');
    });

    test('a wildcard leaves out empty segments, as the route does', () {
      final router = Router()
        ..get('/files/{path*}', (_) => null).name('files')
        ..get('/{path*}', (_) => null).name('page')
        ..compile(MiddlewareRegistry());
      for (final (value, path) in [
        ('/a/b', 'a/b'),
        ('a//b/', 'a/b'),
        ('//cdn.test/x', 'cdn.test/x'),
        ('a b/c?d#e', 'a%20b/c%3Fd%23e'),
      ]) {
        expect(router.url('files', params: {'path': value}), '/files/$path');
        expect(router.url('page', params: {'path': value}), '/$path');
        // What the route receives is the same with and without them.
        expect(
          router.lookup('GET', '/files/$path')!.params,
          router
              .lookup(
                'GET',
                '/files/${value.split('/').map(Uri.encodeComponent).join('/')}',
              )!
              .params,
        );
      }
    });

    test('a "." or ".." segment is refused', () {
      for (final (name, param, value) in [
        ('posts.show', 'post', '..'),
        ('posts.show', 'post', '.'),
        ('files.show', 'path', '..'),
        ('files.show', 'path', 'a/../b'),
        ('files.show', 'path', './a'),
      ]) {
        expect(
          () => router.url(name, params: {param: value}),
          throwsA(isA<ArgumentError>().having((e) => e.name, 'name', param)),
          reason: value,
        );
      }
      for (final value in ['...', '.env', 'a..b', '%2e%2e']) {
        expect(
          Uri.parse(
            'http://h${router.url('posts.show', params: {'post': value})}',
          ).pathSegments,
          ['posts', value],
        );
      }
    });
  });
}
