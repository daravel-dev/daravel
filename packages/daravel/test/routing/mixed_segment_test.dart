import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A segment is fixed text or one parameter. Both in one was registered as
/// fixed text, or as one parameter with a name nobody asks for
/// (`id}-{token`); it is refused, with the way to write it.
void main() {
  test('a parameter beside fixed text or another one is refused', () {
    for (final (path, segment) in [
      ('/files/{name}.{ext}', '{name}.{ext}'),
      ('/files/report.{ext}', 'report.{ext}'),
      ('/@{user}/posts', '@{user}'),
      ('/{from}-{to?}', '{from}-{to?}'),
      ('/x{path*}', 'x{path*}'),
      ('/{a', '{a'),
      ('/files/:name.json', ':name.json'),
    ]) {
      expect(
        () => Router().get(path, (_) => null),
        throwsA(
          isA<ArgumentError>().having(
            (error) => '$error',
            'message',
            allOf(contains(segment), contains(path), contains('where')),
          ),
        ),
        reason: path,
      );
    }
  });

  test('also across a group and its prefix', () {
    expect(
      () => Router().group(
        prefix: 'v{version}',
        (router) => router.get('/users', (_) => null),
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('the forms of one parameter, and fixed text, are not', () {
    final router = Router();
    for (final path in [
      '/a/{post}',
      '/b/{post:slug}',
      '/c/{post?}',
      '/d/{post:slug?}',
      '/e/{path*}',
      '/f/*path',
      '/g/:id',
      '/h/{post-id}',
      '/robots.txt',
      '/.well-known/a:b',
    ]) {
      router.get(path, (_) => null);
    }
    router.compile(MiddlewareRegistry());
    expect(router.routes, hasLength(10));
  });

  test('the way the message names: one parameter and its form', () {
    final router = Router()
      ..get('/files/{file}', (_) => null).where('file', r'[\w-]+\.(?:pdf|csv)')
      ..compile(MiddlewareRegistry());
    expect(router.lookup('GET', '/files/a.pdf')!.params, {'file': 'a.pdf'});
    expect(router.lookup('GET', '/files/a.exe'), isNull);
  });
}
