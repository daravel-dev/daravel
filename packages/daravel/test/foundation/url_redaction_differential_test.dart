import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'fixtures/url_redaction_before_1035.dart' as before;

/// Texts of random pieces, each with markers no other piece holds. What the
/// version before #1035 masked stays masked, and a second pass of
/// `redactUrl` and `redactUrlInText` changes nothing.
void main() {
  const pieces = [
    'https://', 'http://', 'redis://', 'pgsql://', 'git+https://', '//', //
    '://', ':', '/', '?', '#', '&', ';', '=', '@', '@', ':', '%', '%4',
    '%3A%2F%2F', '%3a%2f%2f', '%253A%252F%252F', '%3A', '%2F', '%40', '%3D',
    '%26', '%3F', '%23', '%25', '%2540', '%20', ' ', ' ', '\n', '\t', '"',
    ',', '|', '(', ')', '[', ']', '[::1]', ':8443', ':8443/', '***',
    'token=', 'password=', 'key=', 'next=', 'next=https%3A%2F%2F', 'page=2',
    'passwo%3Drd=', 'https://u:', '@h/db', '@db.example.com', 'app:', 'é',
    'hooks.slack.com/services/', 'discord.com/api/webhooks/',
    'api.telegram.org/bot', '.png', '/logo@2x.png', 'https://a/?next=',
  ];

  (String, List<String>) sample(int seed) {
    final r = Random(seed);
    final text = StringBuffer(
      const ['', 'https://', 'pgsql://', 'https://a/?next='][r.nextInt(4)],
    );
    final markers = <String>[];
    for (var i = 2 + r.nextInt(12); i > 0; i--) {
      if (r.nextInt(5) < 2) {
        markers.add('Zq${markers.length}Xv');
        text.write(markers.last);
      } else {
        text.write(pieces[r.nextInt(pieces.length)]);
      }
    }
    return ('$text', markers);
  }

  final functions =
      <String, (String Function(String), String Function(String))>{
        'redactUrl': (before.redactUrl, redactUrl),
        'redactUrl, a lone user is the password': (
          (url) => before.redactUrl(url, loneUserIsPassword: true),
          (url) => redactUrl(url, loneUserIsPassword: true),
        ),
        'redactUrlInText': (before.redactUrlInText, redactUrlInText),
        'redactUrlPassword': (before.redactUrlPassword, redactUrlPassword),
        'redactUrlPassword, a lone user is the password': (
          (url) => before.redactUrlPassword(url, loneUserIsPassword: true),
          (url) => redactUrlPassword(url, loneUserIsPassword: true),
        ),
      };

  for (final MapEntry(key: name, value: (old, now)) in functions.entries) {
    test('$name: 150 000 texts, nothing masked before is readable', () {
      final readable = <String>[];
      final unstable = <String>[];
      var masked = 0;
      for (var seed = 0; seed < 150000; seed++) {
        final (text, markers) = sample(seed);
        final was = old(text);
        final out = now(text);
        for (final marker in markers) {
          if (!was.contains(marker)) {
            masked++;
            if (out.contains(marker)) {
              readable.add('seed $seed: $marker in $text -> $was, now $out');
            }
          }
        }
        final again = now(out);
        if (again != out && !name.startsWith('redactUrlPassword')) {
          unstable.add('seed $seed: $text -> $out -> $again');
        }
      }
      expect(masked, greaterThan(10000), reason: 'the sample masks enough');
      expect(readable.take(10), isEmpty, reason: '${readable.length} texts');
      expect(unstable.take(10), isEmpty, reason: '${unstable.length} texts');
    });
  }
}
