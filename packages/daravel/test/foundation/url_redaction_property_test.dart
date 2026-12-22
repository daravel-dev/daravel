import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Tokens built from a grammar of URLs (`redactUrlInText`, `redactUrl`):
/// credential forms whose secret is marked, benign URLs, separators and
/// benign tails, 1 to 4 URLs a token. Three properties:
///
/// - P1: no secret of a promised form is left in the output;
/// - P2: a token of benign URLs only comes out exactly as it went in;
/// - P3: every benign URL of a token comes out whole (masking stays inside
///   the URLs that carry credentials).
///
/// The forms the contract leaves out (a password holding `://`, one that
/// starts with digits and holds `?`, `#` or a second `/`) are not built:
/// see the known limits of `redactUrlPassword`.
void main() {
  // A secret marker: unique, and never a sensitive pair name.
  var secrets = 0;
  String secret() => 'Zq${secrets++}Xv';

  /// A URL carrying credentials, with the secret it hides.
  (String, String) credential(Random r) {
    final s = secret();
    final scheme = ['pgsql', 'redis', 'https', 'amqp'][r.nextInt(4)];
    final url = switch (r.nextInt(11)) {
      // A: user info in the authority.
      0 => '$scheme://app:$s@db.example.com/shop',
      // B: a password holding `/`, `?` or `#`, not starting with digits.
      1 => '$scheme://app:pa${['/', '?', '#'][r.nextInt(3)]}$s@db/shop',
      // C: a port-shaped password of digits, `/` and one segment.
      2 => '$scheme://my:1234/$s@cache/0',
      // C, with an `@` inside that segment.
      3 => '$scheme://my:1234/a@$s@cache/0',
      // D: a path segment `name:password@` after an authority without `:`.
      4 => '$scheme://gateway/app:$s@h1/p',
      // D, after a port and another segment.
      5 => '$scheme://gateway:8443/x/app:$s@h1/p',
      // D, after an IPv6 host without a port.
      6 => '$scheme://[2001:db8::1]/x/app:$s@h1/p',
      // D, after user info, a lone user and a port, or a first segment
      // that starts with `@`.
      7 => '$scheme://u@gateway/x/app:$s@h1/p',
      8 => '$scheme://git@gateway:8443/x/app:$s@h1/p',
      9 => '$scheme://gateway:8443/@alice/app:$s@h1/p',
      // E: user info whose password holds an `@`.
      _ => '$scheme://app:p@$s@db.example.com/shop',
    };
    return (url, s);
  }

  /// A URL without credentials, promised to stay whole.
  String benign(Random r) => [
    'https://api.example.com/v1',
    'https://cdn.example.com:8443/assets',
    'https://h.example.com:8080',
    'pgsql://db.example.com/shop',
    'https://example.com/files/a@2x.png',
  ][r.nextInt(5)];

  /// A tail promised to stay whole.
  String tail(Random r) => [
    '',
    '?email=a@b.com',
    '/files/a@2x.png',
    ';contact=ops@example.com',
  ][r.nextInt(4)];

  /// The combinations left out, as the known limits of `redactUrlPassword`
  /// say: a host and port with no path, then `;name=value@…`. The authority
  /// runs to the first `/`, `?` or `#` (RFC 3986 §3.2), so
  /// `https://h:8080;contact=ops@example.com` holds user info `h` and
  /// password `8080;contact=ops`: it is masked, as such user info must be.
  bool excluded(String base, String tail) =>
      base == 'https://h.example.com:8080' && tail.startsWith(';');

  /// How the next URL follows: a separator, or nested in the path or the
  /// query of the one before.
  String join(Random r) =>
      [' ', ',', ';', '|', '&', '=', '/r/', '?next='][r.nextInt(8)];

  /// A token of [count] URLs: its text, its secrets, its benign URLs.
  (String, List<String>, List<String>) token(
    Random r,
    int count, {
    required bool benignOnly,
  }) {
    final text = StringBuffer();
    final hidden = <String>[];
    final kept = <String>[];
    for (var i = 0; i < count; i++) {
      if (i > 0) {
        text.write(join(r));
      }
      final t = tail(r);
      if (!benignOnly && r.nextBool()) {
        final (url, s) = credential(r);
        text.write('$url$t');
        hidden.add(s);
      } else {
        // A benign URL and its tail are kept whole together.
        final base = benign(r);
        final url = '$base${excluded(base, t) ? '' : t}';
        text.write(url);
        kept.add(url);
      }
    }
    return (text.toString(), hidden, kept);
  }

  test('P1 and P3: 6 000 tokens mixing credentials and benign URLs', () {
    final failures = <String>[];
    for (var seed = 0; seed < 6000; seed++) {
      final r = Random(seed);
      final (text, hidden, kept) = token(
        r,
        1 + r.nextInt(4),
        benignOnly: false,
      );
      for (final (name, out) in [
        ('redactUrlInText', redactUrlInText(text)),
        ('redactUrl', redactUrl(text)),
      ]) {
        for (final s in hidden) {
          if (out.contains(s)) {
            failures.add('P1 $name seed $seed: $text -> $out');
          }
        }
        for (final url in kept) {
          if (!out.contains(url)) {
            failures.add('P3 $name seed $seed: $url lost: $text -> $out');
          }
        }
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('P2: 6 000 tokens of benign URLs and tails come out as they went '
      'in', () {
    final failures = <String>[];
    for (var seed = 0; seed < 6000; seed++) {
      final r = Random(seed);
      final (text, _, _) = token(r, 1 + r.nextInt(4), benignOnly: true);
      for (final (name, out) in [
        ('redactUrlInText', redactUrlInText(text)),
        ('redactUrl', redactUrl(text)),
      ]) {
        if (out != text) {
          failures.add('P2 $name seed $seed: $text -> $out');
        }
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('P1 and P2 for a URL nested in a query (#1000): 20 000 of every '
      'credential before every pair', () {
    final failures = <String>[];
    var whole = 0;
    for (var seed = 0; seed < 20000; seed++) {
      final r = Random(seed);
      T one<T>(List<T> of) => of[r.nextInt(of.length)];
      final web = r.nextBool();
      final scheme = web ? one(['https', 'http']) : one(['redis', 'amqp']);
      final s = secret();
      // What stands between the user info and the rest of the token.
      final host = one(['b', 'cache:6379', 'b.example.com', '[::1]:443']);
      final path = one(['', '/', '/x/y', '/file=v1', '/logo@2x.png']);
      // A lone user that holds `name=value` reads as a pair after a web URL
      // without a port or a path.
      final ambiguous = web && !host.contains(':') && path.isEmpty;
      final lone = one([
        s,
        'pa;$s',
        'pa&$s',
        '$s==',
        if (!ambiguous) ...['pa&x=$s', 'pa;x%3D$s', 'pa&x=$s=='],
      ]);
      final password = one([
        's:$s',
        ':$s',
        'u:pa&$s',
        'u:pa;x=$s',
        'u:pa&x%3D$s',
        'u:443&x=$s',
        'u:pa&password=$s',
      ]);
      final kind = r.nextInt(3);
      final user = ['', '$lone@', '$password@'][kind];
      final t = secret();
      final name = one(['password', 'token', 'api_key', 'user[key]', 'sig']);
      final pairs = [
        for (var i = r.nextInt(3); i > 0; i--)
          one(['page=2', 'email=a@b.com', 'at=12:30', 'x']),
        if (r.nextBool())
          '$name${one(['=', '%3D'])}${one(['', 'u@', 'u:p@'])}$t'
              '${one(['', '=='])}',
      ]..shuffle(r);
      final text =
          'https://a/${one(['?', '#', '?page=1&', 'cb?x#'])}'
          'next=$scheme://$user$host$path'
          '${[
            for (final pair in pairs) '${one(['&', ';'])}$pair',
          ].join()}';
      final inText = redactUrlInText(text);
      final inUrl = redactUrl(text);
      for (final (function, out, hidden) in [
        ('redactUrlInText', inText, [s, t]),
        // [redactUrl] keeps a lone user, as its contract says.
        ('redactUrl', inUrl, [if (kind != 1) s, t]),
      ]) {
        if (hidden.any(out.contains)) {
          failures.add('P1 $function seed $seed: $text -> $out');
        }
        final plain = kind == 0 && !text.contains(t);
        // A port without a path, then an `@`: a port or a password.
        final port =
            RegExp(r':\d+(/logo)?[^/]*@').hasMatch(text.substring(18)) ||
            (!web && text.contains('@'));
        if (plain && !port) {
          whole++;
          if (out != text) {
            failures.add('P2 $function seed $seed: $text -> $out');
          }
        }
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
    expect(whole, greaterThan(1000), reason: 'tokens that must stay whole');
  });

  test('P1 and P2 for a percent-encoded nested URL (#1035): 10 000 in a '
      'query or a path, encoded once or twice', () {
    final failures = <String>[];
    for (var seed = 0; seed < 10000; seed++) {
      final r = Random(seed);
      final plain = r.nextBool();
      final (nested, hidden, _) = token(r, 1 + r.nextInt(2), benignOnly: plain);
      var value = Uri.encodeQueryComponent(nested);
      if (r.nextBool()) {
        value = Uri.encodeQueryComponent(value);
      }
      final text = r.nextBool()
          ? 'https://a.example.com/login?page=2&next=$value&email=a@b.com'
          : 'https://a.example.com/r/$value/x?email=a@b.com';
      for (final (name, out) in [
        ('redactUrlInText', redactUrlInText(text)),
        ('redactUrl', redactUrl(text)),
      ]) {
        final expected = hidden.isEmpty
            ? text
            : text.replaceFirst(value, '***');
        if (out != expected) {
          failures.add('$name seed $seed: $nested: $text -> $out');
        }
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('P1 for a password with spaces in text (#1035): 5 000 between benign '
      'URLs', () {
    final failures = <String>[];
    for (var seed = 0; seed < 5000; seed++) {
      final r = Random(seed);
      final (s, t) = (secret(), secret());
      final scheme = ['pgsql', 'redis', 'amqp', 'mysql'][r.nextInt(4)];
      final password = ['one $s', '$s two', '$s/x two'][r.nextInt(3)];
      final first = benign(r);
      final last = benign(r);
      final text =
          '$first failed: $scheme://app:$password@db/shop?token=$t, $last';
      final out = redactUrlInText(text);
      if (out != '$first failed: $scheme://app:***@db/shop?token=*** $last') {
        failures.add('seed $seed: $text -> $out');
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('P2 for log lines that name a server and an address (#1035): 20 000 '
      'stay whole', () {
    final failures = <String>[];
    for (var seed = 0; seed < 20000; seed++) {
      final r = Random(seed);
      T one<T>(List<T> of) => of[r.nextInt(of.length)];
      final server = one([
        'redis://cache:6379',
        'mysql://db:3306',
        'pgsql://db.internal:5432/shop',
        'amqp://[::1]:5672',
        'mongodb://a:27017,b:27017/db',
        'pgsql://db.internal/shop',
        'redis://cache',
        'redis://host:port',
        'sqlite://:memory:',
        'file://C:/a.txt',
      ]);
      final quoted = one([
        server,
        "'$server'",
        '`$server`',
        '($server)',
        '[$server]',
        '"$server"',
        '*$server*',
      ]);
      final words = one(['refused', 'is down', 'timed out after 5 s', 'gone']);
      // `redis://host:port gone for deploy@box:22` reads as a password.
      final port = !server.endsWith(':port');
      final address = one([
        if (port) ...['deploy@box:22', 'deploy@box/srv', 'root@localhost'],
        'ops@example.com',
        'ops@example.com.',
        '<ops@example.com>',
        "'app'@'10.0.0.5'",
        "'app'@'%'",
      ]);
      final text =
          'Error: $quoted${one(['', ',', ':', '.', ';', ' -', ' …'])} '
          '$words${one([',', '.', ':', ';', '', ' -', '!'])} '
          '${one(['ask', 'mail', 'for user', 'see'])} $address';
      final out = redactUrlInText(text);
      if (out != text) {
        failures.add('seed $seed: $text -> $out');
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('P4: 20 000 arbitrary strings never throw', () {
    // Non-ASCII (one and two code units), lone and broken `%`, brackets,
    // `'`, `(` and `)` (which do not cut a token), and every character the
    // rows and pairs read.
    const atoms = [
      'a',
      'Z',
      '0',
      '9',
      '%',
      '%4',
      '%e9',
      '%C3%28',
      '+',
      '=',
      '&',
      ';',
      '?',
      '#',
      '/',
      '//',
      ':',
      '://',
      '@',
      '[',
      ']',
      '[::1]',
      ' ',
      '"',
      "'",
      '(',
      ')',
      'é',
      'ß',
      '日',
      '\u{1F600}',
      '\u{D800}',
      'token',
      'https://',
      'u:p@',
      ':8443',
      'x',
      '\u0000',
      '\t',
    ];
    final failures = <String>[];
    for (var seed = 0; seed < 20000; seed++) {
      final r = Random(seed);
      final text = StringBuffer();
      for (var i = r.nextInt(24); i >= 0; i--) {
        text.write(atoms[r.nextInt(atoms.length)]);
      }
      final input = text.toString();
      try {
        redactUrl(input);
        redactUrl(input, loneUserIsPassword: true);
        redactUrlInText(input);
        redactUrlPassword(input);
        redactUrlPassword(input, loneUserIsPassword: true);
      } on Object catch (error) {
        failures.add('seed $seed: ${Uri.encodeFull(input)}: $error');
      }
    }
    expect(failures.take(20), isEmpty, reason: '${failures.length} failures');
  });

  test('linear: 256 KiB against 1 MiB of each hostile shape, best of 7 '
      'after a warm-up', () {
    const kib = 1024;
    final shapes = <String, String Function(int)>{
      'many @ in one path': (n) => 'x://h/${'a@' * (n ~/ 2)}',
      'many @ after a port': (n) => 'x://h:1/${'a@' * (n ~/ 2)}',
      'many @ after a non-port colon': (n) => 'x://u:p/${'a@' * (n ~/ 2)}',
      'many URLs side by side': (n) => 'x://u:p@h;' * (n ~/ 10),
      'many schemes at one authority': (n) => '${'a://' * (n ~/ 4)}u:p@h',
      'colons in a path': (n) => 'x://h/${':' * n}@',
      'separators in a nested user': (n) =>
          'x://h?a=https://${'b&' * (n ~/ 2)}c=d@e',
      'nested URLs with user info': (n) =>
          'x://h?${'a=https://b&c=d@e&' * (n ~/ 18)}',
      'pairs with a password each': (n) =>
          'x://h?${'token=x://u:p&w@h&' * (n ~/ 18)}',
      '@ and separators in turn': (n) => 'x://h?a=https://${'b@&' * (n ~/ 3)}c',
      'encoded URLs in pairs': (n) =>
          'x://h?${'a=x%3A%2F%2Fu%3Ap%40h&' * (n ~/ 24)}',
      'encoded URLs without a secret, split by `;`': (n) =>
          'x://h?${'a=x%3A%2F%2Fh;' * (n ~/ 16)}',
      'encoded URLs in a path': (n) => 'x://h/${'x%3A%2F%2Fh/' * (n ~/ 14)}',
      'one value encoded twice': (n) =>
          'x://h?a=x%253A%252F%252Fh${'%253Fa%253Dx%25253A' * (n ~/ 19)}',
      'broken escapes': (n) => 'x://h?a=%3A%2F%2F${'%%4' * (n ~/ 3)}',
      'passwords with a space': (n) => 'x://u:p q@h ' * (n ~/ 13),
      'passwords without an @': (n) => 'x://u:p q ' * (n ~/ 11),
      'one password, a long line': (n) => 'x://u:p ${'q ' * (n ~/ 2)}',
      'webhooks': (n) => 'https://discord.com/api/v9/webhooks/x;' * (n ~/ 38),
      'slashes in a webhook path': (n) =>
          'https://discord.com/api/${'/' * n}webhooks/x',
    };
    for (final MapEntry(key: name, value: build) in shapes.entries) {
      final small = build(256 * kib);
      final large = build(1024 * kib);
      int time(String text) {
        final watch = Stopwatch()..start();
        redactUrlInText(text);
        redactUrl(text);
        return watch.elapsedMicroseconds;
      }

      time(small);
      time(large);
      var bestSmall = 1 << 62;
      var bestLarge = 1 << 62;
      for (var round = 0; round < 7; round++) {
        bestSmall = min(bestSmall, time(small));
        bestLarge = min(bestLarge, time(large));
      }
      final ratio = bestLarge / bestSmall;
      // Linear is 4; a scan per `@` or per URL is 16.
      expect(ratio, lessThan(8), reason: '$name: ${ratio.toStringAsFixed(2)}');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('fixed seeds: the shapes found by review', () {
    for (final (input, expected) in [
      // One segment after a port, with an `@` inside it.
      ('redis://my:1234/a@S@h/0', 'redis://my:***@h/0'),
      // An `@` in the path and one in the query of the same URL.
      ('x://a/app:S@h1/p?email=a@b.com', 'x://a/app:***@h1/p?email=a@b.com'),
      ('x://a/app:S@h1/files/a@2x.png', 'x://a/app:***@h1/files/a@2x.png'),
      // Two URLs, no credentials: nothing changes.
      (
        'https://api.example.com:8443,https://cdn.example.com/files/a@2x.png',
        'https://api.example.com:8443,https://cdn.example.com/files/a@2x.png',
      ),
    ]) {
      test(input, () {
        expect(redactUrlInText(input), expected);
        expect(redactUrl(input), expected);
      });
    }
  });
}
