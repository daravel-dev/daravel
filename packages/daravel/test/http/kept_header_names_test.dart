import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// [Headers.keptNames] are not read letter by letter again. Nothing that a
/// request is answered shows them, and a client can send any name: what is
/// kept must stay small whatever is sent.
void main() {
  test('a name of 64 letters is kept, a longer one never', () {
    final longest = 'x-${'a' * 62}';
    final longer = 'x-${'b' * 63}';
    final far = 'x-${'c' * 8000}';
    expect(longest, hasLength(64));

    final headers = Headers();
    for (final name in [longest, longer, far]) {
      headers.set(name, '1');
      expect(headers.has(name), isTrue);
      expect(headers.has('$name-not'), isFalse);
    }

    expect(Headers.keptNames, contains(longest));
    expect(Headers.keptNames, everyElement(hasLength(lessThanOrEqualTo(64))));
  });

  test('128 names are kept, however many are sent', () {
    // So many that no place is left empty.
    for (var i = 0; i < 20000; i++) {
      Headers().set('x-name-$i', '1');
    }

    final kept = Headers.keptNames;
    expect(kept, hasLength(128));
    expect(kept.toSet(), hasLength(128));
    expect(kept, everyElement(startsWith('x-name-')));

    // Each in the place of its hash, where a later one takes over.
    for (var i = 0; i < 20000; i++) {
      Headers().set('x-later-$i', '1');
    }
    expect(Headers.keptNames, hasLength(128));
    expect(Headers.keptNames, everyElement(startsWith('x-later-')));
  });
}
