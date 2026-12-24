import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/body_type.dart';
import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

void main() {
  test('a content type says what its text says, over generated ones', () {
    final random = Random(133);
    const parts = [
      'application/json', 'APPLICATION/JSON', 'application/vnd.api+json', //
      'text/plain', 'application/x-www-form-urlencoded', 'Multipart/Form-Data',
      'multipart/form-data', 'multipart/mixed', '; boundary=json', ';', ' ', '',
      '; boundary="multipart/form-data"', '; charset=utf-8', ',', 'İ', 'K',
      'x=application/x-www-form-urlencoded',
    ];
    final seen = <bool>{};
    for (var i = 0; i < 20000; i++) {
      final text = [
        for (var n = random.nextInt(4); n >= 0; n--)
          parts[random.nextInt(parts.length)],
        if (random.nextInt(50) == 0) 'x' * 300,
      ].join();
      final lower = text.toLowerCase();
      final media = mediaTypeOf(lower);
      final type = BodyType.of(text);
      seen.add(type.isJson);
      expect(type.isJson, media.contains('json'), reason: text);
      expect(
        type.isForm,
        media.contains('application/x-www-form-urlencoded'),
        reason: text,
      );
      expect(
        type.mentionsForm,
        lower.contains('application/x-www-form-urlencoded') ||
            lower.contains('multipart/form-data'),
        reason: text,
      );
      if (multipartBoundary(text) != null) {
        expect(type.isMultipart, isTrue, reason: text);
      }
    }
    expect(seen, {true, false});
  });

  test('no content type is none of them', () {
    final type = BodyType.of(null);
    expect([
      type.isJson,
      type.isForm,
      type.isMultipart,
      type.mentionsForm,
    ], everyElement(isFalse));
  });

  test('a type changed on the way is read again', () async {
    final request = Request.fake(method: 'POST', body: '{"a":1}')
      ..headers.set('content-type', 'text/plain');
    expect(request.isJson, isFalse);
    request.headers.set('content-type', 'application/json');
    expect(request.isJson, isTrue);
    expect(await request.input<int>('a'), 1);
  });
}
