import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Request.schemeAndHttpHost` and `Request.isSameOrigin`: the origin the
/// client used, the forwarded one behind a trusted proxy, which
/// `Response.back` and the session's intended URL compare a URL with
/// (#476).
void main() {
  Request behindProxy({String path = '/'}) =>
      Request.fake(path: path)
        ..applyForwarded(host: 'example.com', scheme: 'https');

  test('schemeAndHttpHost is the start of url', () {
    expect(Request.fake().schemeAndHttpHost, 'http://localhost');
    expect(
      Request.fake(headers: {'host': 'localhost:8080'}).schemeAndHttpHost,
      'http://localhost:8080',
    );
    expect(
      Request.fake(headers: {'host': '[::1]:8080'}).schemeAndHttpHost,
      'http://[::1]:8080',
    );
    final proxied = behindProxy(path: '/a/b');
    expect(proxied.schemeAndHttpHost, 'https://example.com');
    expect(proxied.url, 'https://example.com/a/b');
  });

  test('isSameOrigin compares scheme, host and port', () {
    final direct = Request.fake();
    for (final (url, same) in [
      ('http://localhost/x?y=1', true),
      ('HTTP://LOCALHOST/x', true),
      ('http://localhost:80/x', true),
      ('http://localhost', true),
      ('https://localhost/x', false),
      ('http://localhost:8080/x', false),
      ('http://evil.com/x', false),
      ('http://localhost.evil.com/x', false),
      ('http://localhost@evil.com/', false),
      ('http://evil.com@localhost/', false),
      (r'http://evil.com\@localhost/', false),
      // Dart and browsers read this as localhost, other parsers as user
      // info of evil.com: refused.
      (r'http://localhost\@evil.com/', false),
      (r'http:\\localhost/x', false),
      ('http://localhost/\t/x', false),
      ('http://localhost/ x', false),
      ('//localhost/x', false),
      ('/x', false),
      ('javascript:alert(1)', false),
      ('', false),
    ]) {
      expect(direct.isSameOrigin(url), same, reason: url);
    }
  });

  test('behind a trusted proxy, the forwarded origin is the own one', () {
    final proxied = behindProxy();
    expect(proxied.isSameOrigin('https://example.com/form'), isTrue);
    expect(proxied.isSameOrigin('https://example.com:443/form'), isTrue);
    expect(proxied.isSameOrigin('http://example.com/form'), isFalse);
    expect(proxied.isSameOrigin('http://localhost/form'), isFalse);
    final ipv6 = Request.fake()..applyForwarded(host: '::1', port: 8443);
    expect(ipv6.isSameOrigin('http://[::1]:8443/x'), isTrue);
    expect(ipv6.isSameOrigin('http://[::1]/x'), isFalse);
  });

  test('back() follows a Referer of the origin the client used', () {
    final proxied = Request.fake(
      method: 'POST',
      headers: {'referer': 'https://example.com/posts/new?draft=1'},
    )..applyForwarded(host: 'example.com', scheme: 'https');
    expect(
      Response.back(proxied).headers['location'],
      'https://example.com/posts/new?draft=1',
    );
    final downgraded = Request.fake(
      method: 'POST',
      headers: {'referer': 'http://example.com/posts/new'},
    )..applyForwarded(host: 'example.com', scheme: 'https');
    expect(
      Response.back(downgraded, fallback: '/home').headers['location'],
      '/home',
    );
  });

  test('back() follows a previous URL of this site only', () {
    String? to(String previous) => Response.back(
      Request.fake(method: 'POST'),
      previous: previous,
      fallback: '/home',
    ).headers['location'];
    for (final own in [
      'http://localhost/form?step=2',
      '/form?step=2',
      '/form#errors',
    ]) {
      expect(to(own), own);
    }
    for (final foreign in [
      'https://evil.example/form',
      'http://localhost.evil.example/',
      'http://localhost@evil.example/',
      '//evil.example/form',
      r'/\evil.example',
      '/\t/evil.example',
      'javascript:alert(1)',
      'form',
      '',
    ]) {
      expect(to(foreign), '/home', reason: foreign);
    }
  });
}
