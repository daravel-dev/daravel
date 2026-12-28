import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Which answer a client prefers, as Laravel's `InteractsWithContentTypes`
/// reads `Accept`: the type it asks for first, by `q` and then by order.
void main() {
  Request asks(String? accept, [Map<String, String> more = const {}]) =>
      Request.fake(headers: {'accept': ?accept, ...more});

  test('the preferred type decides whether JSON is wanted', () {
    for (final (accept, json) in [
      ('application/json', true),
      ('Application/JSON; charset=utf-8', true),
      ('application/vnd.api+json', true),
      ('application/problem+json;q=0.2', true),
      ('application/json, text/plain, */*', true),
      ('text/html;q=0.5, application/json', true),
      ('application/json;q=0.9, text/html;q=0.8', true),
      ('application/json;q=0.1, text/html', false),
      ('text/html, application/json', false),
      (
        'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        false,
      ),
      ('*/*, application/json', false),
      // A comma in quotes divides nothing.
      ('text/html;a=", application/json;q=1, ";q=0.5, text/plain', false),
      ('text/html;a="x, y";q=0.1, application/json;q=0.2', true),
      // The weight is what PHP's `(float)` reads of the text: 0 of none.
      ('application/json;q=NaN, text/html;q=0.9', false),
      ('text/html;q=high, application/json;q=0.9', true),
      ('text/html;q=, application/json;q=0.1', true),
      ('text/html;q=0.2x, application/json;q=0.3', true),
      ('text/html;q=.2, application/json;q=1.', true),
      ('text/html;q=-1, application/json;q=0', true),
      ('text/html;q, application/json;q=0.9', false),
      // A type given twice counts as it was given last.
      ('application/json, text/html;q=0.5, application/json;q=0.1', false),
      (', ,application/json', true),
      (';;, application/json', true),
      (r'text/html;q=0.1, application/json;a="\', true),
      (';', false),
      ('"', false),
      ('', false),
      (null, false),
    ]) {
      final request = asks(accept);
      expect(request.wantsJson, json, reason: '$accept');
      expect(request.expectsJson, json, reason: '$accept');
    }
  });

  test('several Accept lines are one', () {
    final request = asks('application/json;q=0.1');
    request.headers.add('accept', 'text/html');
    expect(request.wantsJson, isFalse);
  });

  test('a script that takes any type expects JSON, not one of PJAX', () {
    const ajax = {'x-requested-with': 'XMLHttpRequest'};
    for (final (accept, json) in [
      (null, true),
      ('*/*', true),
      ('*', true),
      ('*/*;q=0.5', true),
      ('text/html;q=0.5, */*', true),
      ('*/*;q=0.5, text/html', false),
      ('text/html, application/xhtml+xml', false),
    ]) {
      final request = asks(accept, ajax);
      expect(request.expectsJson, json, reason: '$accept');
      expect(request.wantsJson, isFalse, reason: '$accept');
      expect(
        asks(accept, {...ajax, 'x-pjax': 'true'}).expectsJson,
        isFalse,
        reason: 'pjax, $accept',
      );
    }
    expect(asks('*/*').expectsJson, isFalse);
  });

  test('acceptsHtml asks whether HTML is named at all', () {
    expect(asks('application/json, Text/HTML;q=0.1').acceptsHtml, isTrue);
    expect(asks('application/json;a="text/html"').acceptsHtml, isFalse);
    expect(asks('*/*').acceptsHtml, isFalse);
    expect(asks(null).acceptsHtml, isFalse);
  });

  test('a long header is read in one pass', () {
    // 64 KiB of what a pattern with backtracking would go through again.
    final watch = Stopwatch()..start();
    for (final part in ['"', r'"\', ',', 'a;', '=";', 'a/b,']) {
      asks(part * (65536 ~/ part.length)).expectsJson;
    }
    expect(watch.elapsedMilliseconds, lessThan(3000));
  });
}
