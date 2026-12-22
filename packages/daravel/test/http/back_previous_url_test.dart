import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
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

  test('behind a trusted proxy this site is the forwarded one', () {
    String? to(String previous) => Response.back(
      Request.fake(method: 'POST')
        ..applyForwarded(host: 'example.com', scheme: 'https'),
      previous: previous,
      fallback: '/home',
    ).headers['location'];
    expect(to('https://example.com/form'), 'https://example.com/form');
    expect(to('https://example.com:443/form'), 'https://example.com:443/form');
    expect(to('http://example.com/form'), '/home');
    expect(to('https://example.com:8443/form'), '/home');
    expect(to('http://localhost/form'), '/home');
  });
}
