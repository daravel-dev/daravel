import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';
import '../support/own_time.dart';

/// Shared URL redaction supports database, Redis, and upstream messages
/// without requiring a valid URL.
void main() {
  const secret = 'S3cr3tPW';

  test('the password is masked whatever the shape', () {
    for (final (url, expected) in [
      ('pgsql://u:$secret@h/db', 'pgsql://u:***@h/db'),
      ('pgsql://u:$secret@ss@h/db', 'pgsql://u:***@h/db'),
      ('pgsql://u:$secret/x?y#z@h/db', 'pgsql://u:***@h/db'),
      ('PGSQL://u:$secret@h/db', 'PGSQL://u:***@h/db'),
      ('mysql+ssl://u:$secret@h/db', 'mysql+ssl://u:***@h/db'),
      ('redis://:$secret@host', 'redis://:***@host'), // no user
      ('postgres://u:$secret@[::1/db', 'postgres://u:***@[::1/db'),
      // No `//`: the scheme cannot be told from a user name, so the user
      // is masked too (more, never less).
      ('pgsql:u:$secret@h/db', 'pgsql:***@h/db'),
      // The last `@` of the authority, so an `@` in the query
      // leaves the path and the query alone.
      ('pgsql://u:$secret@h/db?a=b@c', 'pgsql://u:***@h/db?a=b@c'),
      // No valid scheme, and a password holding `:`.
      ('app:$secret@host/db', 'app:***@host/db'),
      ('postgres//app:$secret@host/db', 'postgres//app:***@host/db'),
      ('//app:$secret@bad host/db', '//app:***@bad host/db'),
      ('app:P1:$secret@host:5432/db', 'app:***@host:5432/db'),
      ('pgsql://app:P1:$secret@host/db', 'pgsql://app:***@host/db'),
      // A `://` after the `@` (in the query) is not the scheme's.
      ('app:$secret@host/?next=https://x', 'app:***@host/?next=https://x'),
      // A `://` inside the password: not a scheme's, since what precedes
      // it is no scheme.
      ('app:pa://$secret@host/db', 'app:***@host/db'),
      ('//app:pa://$secret@host', '//app:***@host'),
      ('pgsql://app:pa://$secret@h/db', 'pgsql://app:***@h/db'),
      ('1x://app:$secret@h', '1x:***@h'), // a scheme starts with a letter
    ]) {
      expect(redactUrlPassword(url), expected, reason: url);
    }
  });

  test('redactUrl masks sensitive pairs in the query and the fragment', () {
    for (final (url, expected) in [
      (
        'https://app.test/cb#access_token=$secret&id_token=$secret&state=s1',
        'https://app.test/cb#access_token=***&id_token=***&state=s1',
      ),
      (
        'https://h/p?token=$secret&page=2#api_key=$secret',
        'https://h/p?token=***&page=2#api_key=***',
      ),
      ('https://h/p#section-2', 'https://h/p#section-2'), // no pairs
      // A `?` after the `#` belongs to the fragment, read as pairs too.
      ('https://h/p#a?token=x', 'https://h/p#a?token=***'),
      ('https://h/p?page=1#top', 'https://h/p?page=1#top'),
    ]) {
      expect(redactUrl(url), expected, reason: url);
    }
  });

  group('authority, pair separators and encoded names', () {
    test('an `@` after the authority does not swallow the URL', () {
      for (final (url, expected) in [
        (
          'https://host:8080/p?token=$secret&email=a@b',
          'https://host:8080/p?token=***&email=a@b',
        ),
        ('https://h/a@b/c', 'https://h/a@b/c'),
        // A password holding `/`, `?` or `#` is still masked whole.
        ('pgsql://u:pa/$secret@h/db', 'pgsql://u:***@h/db'),
        ('pgsql://u:pa?$secret@h/db', 'pgsql://u:***@h/db'),
        ('pgsql://u:pa#$secret@h/db', 'pgsql://u:***@h/db'),
        ('pgsql://u:p@$secret@h/db', 'pgsql://u:***@h/db'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('IPv6 authorities stay intact when a query contains `@`', () {
      for (final (url, expected) in [
        (
          'https://[::1]:8080/p?email=a@b&token=$secret',
          'https://[::1]:8080/p?email=a@b&token=***',
        ),
        (
          'https://[2001:db8::1]/p?token=$secret&email=a@b',
          'https://[2001:db8::1]/p?token=***&email=a@b',
        ),
        (
          'redis://u:p@[::1]:6379/0?token=$secret',
          'redis://u:***@[::1]:6379/0?token=***',
        ),
        ('https://[bad?token=$secret', 'https://[bad?token=***'),
        (
          'https://[bad?email=a@b&token=$secret',
          'https://[bad?email=a@b&token=***',
        ),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('a password that continues past a port-shaped prefix is masked', () {
      expect(
        redactUrlPassword('redis://my:1234/secret@h/0'),
        'redis://my:***@h/0',
      );
      expect(redactUrlPassword('https://h:443/@user'), 'https://h:443/@user');
      expect(
        redactUrlPassword('https://h:8080/p?email=a@b'),
        'https://h:8080/p?email=a@b',
      );
    });

    test('a `name:password@` path segment is masked after a port too', () {
      for (final (url, expected) in [
        (
          'https://cdn.example:8443/x/app:$secret@files/a.jpg',
          'https://cdn.example:8443/x/app:***@files/a.jpg',
        ),
        (
          'https://cdn.example/x/app:$secret@files/a.jpg',
          'https://cdn.example/x/app:***@files/a.jpg',
        ),
        (
          'x://gw:8080/a/b/app:$secret@h1/p?email=a@b',
          'x://gw:8080/a/b/app:***@h1/p?email=a@b',
        ),
        (
          'https://[::1]:8443/x/app:$secret@files/a.jpg',
          'https://[::1]:8443/x/app:***@files/a.jpg',
        ),
      ]) {
        expect(redactUrl(url), expected, reason: url);
        expect(redactUrlPassword(url), expected, reason: url);
      }
      // As without a port: an `@` in a segment without a `:`, in a
      // parameter, or in the query or fragment stays.
      for (final url in [
        'https://h:8080/x/files/a@2x.png',
        'https://h:8080/x/p;contact=a:b@c',
        'https://h:8080/x/y?u=a:b@c',
        'https://h:8080/x/y?a:b@c',
        'https://h/x/y?a:b@c',
        'https://h:8080/x/y#a:b@c',
        'https://h:8080/x:1/y@z',
      ]) {
        expect(redactUrlPassword(url), url, reason: url);
        expect(redactUrl(url), url, reason: url);
      }
    });

    test('an IPv6 host without a port gets the same path scan', () {
      for (final (url, expected) in [
        (
          'https://[::1]/x/app:$secret@files/a.jpg',
          'https://[::1]/x/app:***@files/a.jpg',
        ),
        (
          'x://[2001:db8::1]/app:$secret@h1/p?email=a@b',
          'x://[2001:db8::1]/app:***@h1/p?email=a@b',
        ),
        // An unmatched bracket: no user info, but the path is read.
        ('https://[::1/x/app:$secret@c', 'https://[::1/x/app:***@c'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
        expect(redactUrlPassword(url), expected, reason: url);
      }
      for (final url in [
        'https://[::1]/files/a@2x.png',
        'https://[::1]/x/p;contact=a:b@c',
        'https://[::1]/x/y?a:b@c',
        'https://[::1]/x/y#a:b@c',
        'https://[::1]/@user',
        'https://[::1/files/a@2x.png',
      ]) {
        expect(redactUrlPassword(url), url, reason: url);
        expect(redactUrl(url), url, reason: url);
      }
      // An IPv6 literal is a host, never a lone user.
      expect(
        redactUrlPassword('redis://[::1]/0@x', loneUserIsPassword: true),
        'redis://[::1]/0@x',
      );
    });

    test('the path is read whatever the authority holds', () {
      for (final (url, expected) in [
        // Row 3 does not claim an `@` that starts the segment.
        (
          'https://h:8443/@alice/app:$secret@files/a.jpg',
          'https://h:8443/@alice/app:***@files/a.jpg',
        ),
        (
          'https://[::1]:8443/@alice/app:$secret@files/a.jpg',
          'https://[::1]:8443/@alice/app:***@files/a.jpg',
        ),
        // Row 3 masks its span, and the path after it is read too: both
        // passwords go, and `a@2x.png` reads as a password of the port.
        (
          'https://h:8443/a@2x.png/app:$secret@files',
          'https://h:***@2x.png/app:***@files',
        ),
        (
          'redis://my:1234/$secret@h/0/at/10:$secret@room',
          'redis://my:***@h/0/at/10:***@room',
        ),
        (
          'redis://my:1234/a@$secret@h/0/app:pw@f',
          'redis://my:***@h/0/app:***@f',
        ),
        // After user info in the authority (rows 1 and 2, a lone user).
        (
          'https://u@h/x/app:$secret@files/a.jpg',
          'https://u@h/x/app:***@files/a.jpg',
        ),
        (
          'https://git@h:8443/x/app:$secret@files/a.jpg',
          'https://git@h:8443/x/app:***@files/a.jpg',
        ),
        (
          'https://u:$secret@h/x/app:$secret@files/a.jpg',
          'https://u:***@h/x/app:***@files/a.jpg',
        ),
        (
          'pgsql://u:pa/ss$secret@h/x/app:$secret@f',
          'pgsql://u:***@h/x/app:***@f',
        ),
        // Read after the user info, not inside it.
        (
          'pgsql://u:pa/x:$secret@h/x/app:$secret@f',
          'pgsql://u:***@h/x/app:***@f',
        ),
      ]) {
        expect(redactUrl(url), expected, reason: url);
        expect(redactUrlPassword(url), expected, reason: url);
      }
      expect(
        redactUrlPassword(
          'redis://$secret@h/x/app:$secret@f',
          loneUserIsPassword: true,
        ),
        'redis://***@h/x/app:***@f',
      );
      for (final url in [
        'https://h:443/@user',
        'https://u@h/files/a@2x.png',
        'https://u:p@h/@alice:example.org',
      ]) {
        expect(redactUrl(url), url.replaceFirst(':p@', ':***@'), reason: url);
      }
    });

    test('the documented limits stay as documented', () {
      // Each is left unmasked on purpose; a change here is a decision.
      for (final url in [
        // A path password holding `=`, `&`, `;` or `/`.
        'https://h/app:c2VjcmV0PT0=@files/a.jpg',
        'https://h/app:a&$secret@files',
        'https://h/app:a;$secret@files',
        'https://h/app:pa/$secret@files',
        // Broken escapes that need different drop counts.
        'https://h/p?to%Zke%n=$secret',
      ]) {
        expect(redactUrl(url), url, reason: url);
      }
      // Only the first `name:password@` segment of a path.
      expect(
        redactUrl('https://h/a:b@c/app:$secret@files'),
        'https://h/a:***@c/app:$secret@files',
      );
      // A password holding `@` before a `/` or `?`: the user info ends at
      // the last `@` of the authority, as in `https://u:p@h/a@2x.png`.
      for (final (url, expected) in [
        ('pgsql://u:p@ss/$secret@h/db', 'pgsql://u:***@ss/$secret@h/db'),
        ('pgsql://u:p@ss?$secret@h/db', 'pgsql://u:***@ss?$secret@h/db'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
        expect(redactUrlPassword(url), expected, reason: url);
      }
      // A password of digits whose segment starts with `@` or holds `&`,
      // `=` or `;` (row 3 reads none, and row 5 needs a `:`).
      for (final url in [
        'redis://my:1234/@$secret@h/0',
        'redis://my:1234/a=$secret@h/0',
        'redis://my:1234/a;$secret@h/0',
        'redis://my:1234/a&$secret@h/0',
      ]) {
        expect(redactUrl(url), url, reason: url);
        expect(redactUrlPassword(url), url, reason: url);
      }
    });

    test(
      'a sensitive value runs to `&` or `#`, as a query parser reads it',
      () {
        for (final (url, expected) in [
          ('https://h/p?token=abc;$secret', 'https://h/p?token=***'),
          (
            'https://h/p?token=abc?$secret&page=2',
            'https://h/p?token=***&page=2',
          ),
          ('https://h/p?token=a;b?c#x=1', 'https://h/p?token=***#x=1'),
          (
            'https://h/p#access_token=a;$secret&s=1',
            'https://h/p#access_token=***&s=1',
          ),
          ('https://h/p?token%3Dabc;$secret&x=1', 'https://h/p?token=***&x=1'),
          // Other pairs still split at `;` and `?`.
          ('https://h/p?page=1;token=$secret', 'https://h/p?page=1;token=***'),
          (
            'https://h/p?next=https://o/cb?token=$secret;$secret&a=1',
            'https://h/p?next=https://o/cb?token=***&a=1',
          ),
        ]) {
          expect(redactUrl(url), expected, reason: url);
        }
      },
    );

    test('a whole name with an array suffix is read without it', () {
      for (final (url, expected) in [
        ('https://h/p?key[]=$secret', 'https://h/p?key[]=***'),
        ('https://h/p?key[0]=$secret', 'https://h/p?key[0]=***'),
        ('https://h/p?sig[]=$secret&x=1', 'https://h/p?sig[]=***&x=1'),
        ('https://h/p?user[key][]=$secret', 'https://h/p?user[key][]=***'),
        (
          'https://h/p?user[key][2][]=$secret',
          'https://h/p?user[key][2][]=***',
        ),
        ('https://h/p?key[name]=$secret', 'https://h/p?key[name]=***'),
        // A whole name in any bracket, the middle ones too.
        (
          'https://h/p?user[key][name]=$secret',
          'https://h/p?user[key][name]=***',
        ),
        (
          'https://h/p?account[pass][new]=$secret',
          'https://h/p?account[pass][new]=***',
        ),
        ('https://h/p?q[sig][v]=$secret&x=1', 'https://h/p?q[sig][v]=***&x=1'),
        (
          'https://h/p?oauth[code][extra]=$secret',
          'https://h/p?oauth[code][extra]=***',
        ),
        (
          'https://h/p?user%5Bkey%5D%5Bname%5D=$secret',
          'https://h/p?user%5Bkey%5D%5Bname%5D=***',
        ),
        ('https://h/p#a[auth][0][x]=$secret', 'https://h/p#a[auth][0][x]=***'),
        ('https://h/p?user[0][key]=$secret', 'https://h/p?user[0][key]=***'),
        ('https://h/p?a[x]y[sig]=$secret', 'https://h/p?a[x]y[sig]=***'),
        // Each `]` closes the nearest `[` before it.
        (
          'https://h/p?user[foo[key][0]=$secret',
          'https://h/p?user[foo[key][0]=***',
        ),
        ('https://h/p?user[foo[key]=$secret', 'https://h/p?user[foo[key]=***'),
        ('https://h/p?a[b[sig]=$secret&x=1', 'https://h/p?a[b[sig]=***&x=1'),
        ('https://h/p?a[[code]]=$secret', 'https://h/p?a[[code]]=***'),
        ('https://h/p?x[y[z[auth]=$secret', 'https://h/p?x[y[z[auth]=***'),
        ('https://h/p?a[b[pass][c]=$secret', 'https://h/p?a[b[pass][c]=***'),
        (
          'https://h/p?user%5Bfoo%5Bkey%5D%5B0%5D=$secret',
          'https://h/p?user%5Bfoo%5Bkey%5D%5B0%5D=***',
        ),
        ('https://h/p#user[foo[key]=$secret', 'https://h/p#user[foo[key]=***'),
        ('https://h/p?token[]=$secret', 'https://h/p?token[]=***'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
      for (final url in [
        'https://h/p?keyword[]=1',
        'https://h/p?user[keys][]=1',
        'https://h/p?design[0]=1',
        'https://h/p?a[]=1&b[0]=2',
        'https://h/p?user[keys][name]=1',
        'https://h/p?a[keyword][passage][codec]=1',
        // Text after a `]` is not a name of its own.
        'https://h/p?product[id]code=SKU-19',
        'https://h/p?user[profile]key=1',
        'https://h/p?pass]age[0]=1',
        'https://h/p?product%5Bid%5Dcode=SKU-19',
        'https://h/p?user%5Bprofile%5Dkey=1',
        'https://h/p?pass%5Dage%5B0%5D=1',
        'https://h/p#product[id]code=SKU-19',
        'https://h/p#user[profile]key=1&pass]age[0]=1',
        'https://h/p?user[foo[keys]=1',
        'https://h/p?a]key[0]=1',
      ]) {
        expect(redactUrl(url), url, reason: url);
      }
    });

    test('a name with characters outside ASCII is read, never thrown on', () {
      for (final url in [
        'https://h/p?café=1',
        'https://h/p#café',
        'https://h/p?a=1&naïve',
        'https://h/p?é%=1',
        'https://h/p?%E9t%C3=1',
        'https://h/p?日本=1&x=2',
        'https://h/p?\u{1F600}=1',
      ]) {
        expect(redactUrl(url), url, reason: url);
      }
      expect(
        redactUrlInText('GET https://h/p?café=1 failed'),
        'GET https://h/p?café=1 failed',
      );
      for (final (url, expected) in [
        ('https://h/p?café_token=$secret', 'https://h/p?café_token=***'),
        ('https://h/p?ÄTOKEN=$secret', 'https://h/p?ÄTOKEN=***'),
        ('https://h/p#x=1&ÿapi_key=$secret', 'https://h/p#x=1&ÿapi_key=***'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('pairs split at `;`, nested queries, and a nested user info', () {
      for (final (url, expected) in [
        ('https://h/p?page=1;token=$secret', 'https://h/p?page=1;token=***'),
        (
          'https://h/p?next=https://other/cb?token=$secret',
          'https://h/p?next=https://other/cb?token=***',
        ),
        (
          'https://app/cb?redirect_uri=https://u:$secret@evil/cb?access_token=$secret',
          'https://app/cb?redirect_uri=https://u:***@evil/cb?access_token=***',
        ),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('names compared decoded, without control characters', () {
      for (final (url, expected) in [
        ('https://h/p?token%3D$secret', 'https://h/p?token=***'),
        ('https://h/p?t%00oken=$secret', 'https://h/p?t%00oken=***'),
        ('https://h/p?tok%ZZen=$secret', 'https://h/p?tok%ZZen=***'),
        ('https://h/p?to%FFken=$secret', 'https://h/p?to%FFken=***'),
        ('https://h/p?t%6f%FFken=$secret', 'https://h/p?t%6f%FFken=***'),
        ('https://h/p?to%C3%28ken=$secret', 'https://h/p?to%C3%28ken=***'),
        ('https://h/p?Api%5FKey=$secret', 'https://h/p?Api%5FKey=***'),
        ('https://h/p?user[token]=$secret', 'https://h/p?user[token]=***'),
        ('https://h/p?user[key]=$secret', 'https://h/p?user[key]=***'),
        (
          'https://h/p?data[password]=$secret',
          'https://h/p?data[password]=***',
        ),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('a broken escape masks the name under every reading of it', () {
      for (final (url, expected) in [
        // The broken `%` dropped with one following character.
        ('https://h/p?toke%4n=$secret', 'https://h/p?toke%4n=***'),
        ('https://h/p?to%Zken=$secret', 'https://h/p?to%Zken=***'),
        ('https://h/p?toke%4n%3D$secret', 'https://h/p?token=***'),
        // Dropped with two.
        ('https://h/p?tok%ZZen=$secret', 'https://h/p?tok%ZZen=***'),
        // Dropped alone.
        ('https://h/p?tok%en=$secret', 'https://h/p?tok%en=***'),
        // At the end of the name.
        ('https://h/p?token%=$secret', 'https://h/p?token%=***'),
        ('https://h/p?token%4=$secret', 'https://h/p?token%4=***'),
        // No reading is sensitive: left as it was.
        ('https://h/p?page%2=1', 'https://h/p?page%2=1'),
        ('https://h/p?pa%Zge=1', 'https://h/p?pa%Zge=1'),
      ]) {
        expect(redactUrl(url), expected, reason: url);
      }
    });

    test('free-form text masks each URL without changing other text', () {
      const text =
          'GET /health failed; primary pgsql://u1:PASS1@h1/db '
          'replica pgsql://u2:PASS2@h2/db (state: unavailable)';
      expect(
        redactUrlInText(text),
        'GET /health failed; primary pgsql://u1:***@h1/db '
        'replica pgsql://u2:***@h2/db (state: unavailable)',
      );
      expect(
        redactUrlInText('Bad state: internal://u:PASS@host refused'),
        'Bad state: internal://u:***@host refused',
      );
      expect(
        redactUrlInText(
          "'(pgsql://u:PASS@h)' [redis://u:OTHER@h] {https://h/p}",
        ),
        "'(pgsql://u:***@h)' [redis://u:***@h] {https://h/p}",
      );
      expect(
        redactUrlInText('pgsql://u:PASS@h,redis://u:OTHER@h'),
        'pgsql://u:***@h,redis://u:***@h',
      );
      // Nested in a query, an `&` or `;` may be part of the user info or
      // begin the next pair, and a pair keeps its name.
      for (final (input, masked) in [
        (
          'https://a/?next=https://b&password=user@S3cret',
          'https://a/?next=https://b&password=***',
        ),
        (
          'https://a/?next=https://b&user%5Bkey%5D=u@S3cret',
          'https://a/?next=https://b&user%5Bkey%5D=***',
        ),
        (
          'https://a/?next=https://u:pa;S3cret@b/file=v1',
          'https://a/?next=https://u:***@b/file=v1',
        ),
        (
          'https://a/?next=https://u:pa&x=S3cret@b/file=v1',
          'https://a/?next=https://u:***@b/file=v1',
        ),
        (
          'https://a/?next=//u:S3cret@h/https://b',
          'https://a/?next=//u:***@h/https://b',
        ),
      ]) {
        expect(redactUrlInText(input), masked, reason: input);
      }
      expect(
        redactUrlInText('failed redis://PASS@h,redis://OTHER@h2'),
        'failed redis://***@h,redis://***@h2',
      );
      expect(redactUrlInText('redis://se://PASS@h'), 'redis://se:***@h');
    });

    test('a nested URL with a port does not hide the next pair (#1000)', () {
      for (final (url, expected) in [
        // The `&` begins a pair or is part of a password `443&password=…`:
        // both are masked, and with them the name between.
        ('?next=https://b:443&password=user@$secret', '?next=https://b:***'),
        (
          '?next=https://b:443&password=user@$secret&page=2',
          '?next=https://b:***&page=2',
        ),
        (
          '?next=https://b:443/logo@2x.png&password=user@$secret',
          '?next=https://b:***',
        ),
        ('#next=https://b:443;token%3Du@$secret', '#next=https://b:***'),
        (
          '?next=https://[::1]:443/x@y;token%3Du@$secret',
          '?next=https://[::1]:***',
        ),
        // A sensitive value goes on after the password in it.
        ('?dsn=redis://u:p&w@h/$secret', '?dsn=***'),
        // The name that shows only decoded is never a part of a password.
        ('?next=https://u:$secret;token%3Dx@b', '?next=https://u:***'),
        // Base64 padding after an encoded `=`.
        ('?token%3D$secret==', '?token=***'),
      ]) {
        final whole = 'https://a/$url';
        expect(redactUrl(whole), 'https://a/$expected', reason: whole);
        expect(redactUrlInText(whole), 'https://a/$expected', reason: whole);
      }
    });

    test('in text, a lone user nested in a query is masked (#1000)', () {
      for (final (text, expected) in [
        ('?next=redis://$secret@cache:6379', '?next=redis://***@cache:6379'),
        (
          '?next=redis://pa;$secret@cache:6379&token=u@v',
          '?next=redis://***@cache:***',
        ),
        (
          '?next=redis://$secret==@cache:6379&page=2',
          '?next=redis://***@cache:6379&page=2',
        ),
        ('?next=redis://pa&x=$secret@cache', '?next=redis://***@cache'),
        ('?next=https://pa&x=$secret@h/o/r.git', '?next=https://***@h/o/r.git'),
        ('?next=https://pa;$secret==@h', '?next=https://***@h'),
        ('#next=https://$secret@h/o/r.git', '#next=https://***@h/o/r.git'),
        (
          '?next=https://$secret@h&email=a@b.com',
          '?next=https://***@h&email=a@b.com',
        ),
      ]) {
        expect(
          redactUrlInText('GET https://a/$text failed'),
          'GET https://a/$expected failed',
          reason: text,
        );
      }
    });

    test('only a whole scheme of the web reads `&name=value@host` as a '
        'pair', () {
      for (final scheme in ['git+https', 'my-http', 'amqp.ws', 's1wss']) {
        final text = 'https://a/?next=$scheme://pa&x=$secret@cache';
        expect(
          redactUrlInText(text),
          'https://a/?next=$scheme://***@cache',
          reason: text,
        );
      }
      // What stands before the first letter is not part of the scheme.
      for (final scheme in ['https', 'HTTP', 'ws', 'wss', '1https']) {
        final text = 'https://a/?next=$scheme://b&email=a@b.com';
        expect(redactUrlInText(text), text);
      }
    });

    test('a `?` or `#` in a password begins no query for the URLs after '
        'it', () {
      for (final c in ['?', '#']) {
        expect(
          redactUrlInText('pgsql://u:p${c}q@h1/db,https://pa&x=$secret@h2'),
          'pgsql://u:***@h1/db,https://***@h2',
        );
        // One after the password does.
        final nested = 'h1/db${c}next=https://b&email=a@b.com';
        expect(
          redactUrlInText('pgsql://u:p${c}q@$nested'),
          'pgsql://u:***@$nested',
        );
      }
    });

    test('a lone user before a port, with another `@` after it (#1000)', () {
      for (final separator in ['|owner=', ',owner=', '\u00a0', ';']) {
        final rest = 'S3cret@cache:6379${separator}ops@example.org';
        const expected = 'redis://***@cache:***@example.org';
        expect(
          redactUrlInText('REDIS_URL=redis://$rest'),
          'REDIS_URL=$expected',
        );
        expect(
          redactUrlPassword('redis://$rest', loneUserIsPassword: true),
          expected,
        );
        expect(redactUrl('redis://$rest', loneUserIsPassword: true), expected);
      }
      // A user that is an e-mail address, and its password.
      expect(
        redactUrlInText('pgsql://ops@example.org:$secret@db/shop'),
        'pgsql://***@example.org:***@db/shop',
      );
    });

    test('ordinary nested URLs and pairs stay whole', () {
      for (final url in [
        'https://a/?next=https://b:443&page=2',
        'https://a/?next=https://b:443/x&email=a@b.com',
        'https://a/?next=https://b&email=a@b.com',
        'https://a/?next=https://b&email%3Da@b.com',
        'https://a/?next=https://b;contact=ops@example.com',
        'https://a/?next=https://b.example.com/files/a@2x.png&page=1',
        'https://a/?next=https://b/cb?email=a@b.com&page=1',
        'https://a/?next=//b/x&email=a@b.com',
        'https://a/?next=https://[::1]:8080/x&email=a@b.com#top',
        'https://a/?q=a&b;c=d&email=a@b.com&at=12:30',
        'https://a/?next=redis://cache:6379&page=2',
      ]) {
        expect(redactUrl(url), url);
        expect(redactUrlInText(url), url);
      }
    });

    test("`'`, `(` and `)` do not end a URL in text", () {
      // RFC 3986 allows them raw in user info, paths and query values.
      for (final (text, expected) in [
        (
          'check failed: pgsql://app:pa($secret@db/shop refused',
          'check failed: pgsql://app:***@db/shop refused',
        ),
        (
          "check failed: pgsql://app:pa'$secret@db/shop refused",
          'check failed: pgsql://app:***@db/shop refused',
        ),
        (
          'check failed: pgsql://app:S3C)$secret@db/shop refused',
          'check failed: pgsql://app:***@db/shop refused',
        ),
        (
          'GET https://h/x/app:pa($secret@files/a.jpg failed',
          'GET https://h/x/app:***@files/a.jpg failed',
        ),
        ('GET https://h/p?token=ab($secret x', 'GET https://h/p?token=*** x'),
        // In prose, a closing `)` or `'` after a masked value is taken
        // into it; one after a URL without a sensitive value stays.
        (
          'refused (https://h/p?token=$secret) twice',
          'refused (https://h/p?token=*** twice',
        ),
        (
          "refused 'https://h/p?token=$secret' twice",
          "refused 'https://h/p?token=*** twice",
        ),
        ('see (https://h/p?page=2) now', 'see (https://h/p?page=2) now'),
        ("'(pgsql://u:$secret@h)'", "'(pgsql://u:***@h)'"),
      ]) {
        expect(redactUrlInText(text), expected, reason: text);
      }
    });

    test('in text, every `scheme://` starts a URL, whatever is before it', () {
      for (final (text, expected) in [
        // Two URLs joined by `,name=`, `&`, `;` or `|`.
        (
          'Bad state: primary=pgsql://u1:PASS1@h1/db,replica=pgsql://u2:PASS2@h2/db',
          'Bad state: primary=pgsql://u1:***@h1/db,replica=pgsql://u2:***@h2/db',
        ),
        (
          'primary=pgsql://u1:PASS1@h1/db&replica=pgsql://u2:PASS2@h2/db end',
          'primary=pgsql://u1:***@h1/db&replica=pgsql://u2:***@h2/db end',
        ),
        (
          'pgsql://u1:PASS1@h1/db;pgsql://u2:PASS2@h2/db',
          'pgsql://u1:***@h1/db;pgsql://u2:***@h2/db',
        ),
        (
          'pgsql://u1:PASS1@h1/db|pgsql://u2:PASS2@h2/db',
          'pgsql://u1:***@h1/db|pgsql://u2:***@h2/db',
        ),
        // Nested in a query, a bare query or a path after a port.
        (
          'redirect to https://app/cb?next=https://u:PASS@h/x refused',
          'redirect to https://app/cb?next=https://u:***@h/x refused',
        ),
        (
          'GET https://h:8080/r?https://u:PASS@h2/x',
          'GET https://h:8080/r?https://u:***@h2/x',
        ),
        (
          'GET https://h:8080/r/https://u:PASS@h2/x',
          'GET https://h:8080/r/https://u:***@h2/x',
        ),
        // Credentials in a path segment, one URL after another: each its
        // own, as for one URL alone.
        (
          'x://a/app:PASS1@h1;x://b/app:PASS2@h2',
          'x://a/app:***@h1;x://b/app:***@h2',
        ),
        // A digit before the scheme is not part of it.
        ('x=1pgsql://u:PASS@h/db', 'x=1pgsql://u:***@h/db'),
        // A query value that looks like a URL stays masked by its name.
        ('https://h/p?token=abc://PASS', 'https://h/p?token=***'),
        // URLs without a password stay as they are.
        (
          'a=https://h1/p,b=https://h2/q;c=http://h3:80/@user|d=s3://b/k',
          'a=https://h1/p,b=https://h2/q;c=http://h3:80/@user|d=s3://b/k',
        ),
      ]) {
        expect(redactUrlInText(text), expected, reason: text);
      }
    });

    test('redactUrl masks a URL nested in the path or the query', () {
      for (final (url, expected) in [
        (
          'https://h:8080/r/https://u:$secret@h2/x',
          'https://h:8080/r/https://u:***@h2/x',
        ),
        (
          'https://h:8080/r?https://u:$secret@h2/x',
          'https://h:8080/r?https://u:***@h2/x',
        ),
        (
          'https://u:$secret@proxy/r/https://v:$secret@h2/x?token=$secret',
          'https://u:***@proxy/r/https://v:***@h2/x?token=***',
        ),
        (
          'x://a/app:$secret@h1;x://b/app:$secret@h2',
          'x://a/app:***@h1;x://b/app:***@h2',
        ),
        // Only the URL's own user info is a lone password.
        (
          'redis://$secret@h/0?next=https://user@h2/',
          'redis://***@h/0?next=https://user@h2/',
        ),
      ]) {
        final masked = url.startsWith('redis')
            ? redactUrl(url, loneUserIsPassword: true)
            : redactUrl(url);
        expect(masked, expected, reason: url);
      }
    });

    test('short names match whole only', () {
      expect(
        redactUrl(
          'https://h/p?sig=$secret&key=$secret&code=$secret&auth=$secret'
          '&pass=$secret&design=1&keyword=2&signin=3',
        ),
        'https://h/p?sig=***&key=***&code=***&auth=***&pass=***'
        '&design=1&keyword=2&signin=3',
      );
    });

    test('known limits stay as documented', () {
      // A name encoded twice is not read as `token` (nor by a server).
      expect(
        redactUrl('https://h/p?%2574oken=$secret'),
        'https://h/p?%2574oken=$secret',
      );
      // A fragment without `=` is left alone.
      expect(redactUrl('https://h/p#$secret'), 'https://h/p#$secret');
      // Pre-query matrix parameters are outside pair scanning.
      expect(redactUrl('https://h/p;page=2'), 'https://h/p;page=2');
      // Scheme-like text in a password is included in its masked span.
      expect(redactUrl('redis://se://$secret@h'), 'redis://se:***@h');
      // A password of digits holding `?`, `#` or a second `/` reads as a
      // port and a path, query or fragment (RFC 3986 §3.2): the same text
      // as an `@` there, which stays.
      for (final url in [
        'redis://my:1234/dir/$secret@127.0.0.1:6379/0',
        'pgsql://u:1234?$secret@host/db',
        'pgsql://u:1234#$secret@host/db',
        'https://h:8080/files/a@2x.png',
      ]) {
        expect(redactUrlPassword(url), url, reason: url);
      }
    });

    group('one pass up to 1 MiB of', () {
      void onePass(
        String name,
        String Function(int n) build,
        String Function(String text) redact,
      ) => test(name, () async {
        const mib = 1 << 20;
        // How the processor time of this isolate grows with the text: an
        // eighth first, where quadratic work ends soon. And no more of it
        // than twenty looks at such a text take: seconds would be those of
        // one processor, and of what else it is given to do.
        for (final size in [mib ~/ 8, mib]) {
          await expectLinear(size, within: _looks(20, size), (n) {
            final text = build(n);
            return () => redact(text);
          });
        }
        expect(redact(build(mib)), isNot(contains(secret)));
      }, timeout: const Timeout(Duration(minutes: 2)));

      final urls = <String, String Function(int)>{
        'pairs': (n) => 'https://h/p?${'a=b&' * (n ~/ 4)}',
        'pairs split by `;`, a token last': (n) =>
            'https://h/p?${'a=b;' * (n ~/ 4)}token=$secret',
        'a user name': (n) => 'https://${'u' * n}:$secret@h/db',
        '@ in a path': (n) => 'https://h/${'a@' * (n ~/ 2)}',
        'slashes in a password': (n) => 'pgsql://u:${'/' * n}$secret@h',
        'pairs in a fragment': (n) => 'https://h/p#${'x=1&' * (n ~/ 4)}',
        'broken escapes, a token last': (n) =>
            'https://h/p?${'%ZZ' * (n ~/ 3)}token=$secret',
        'schemes in a path': (n) =>
            'https://h:1/${'a://' * (n ~/ 4)}u:$secret@h',
        'nested URLs with user info': (n) =>
            'https://h/r/${'x://a/b:c@d/' * (n ~/ 12)}x://u:$secret@h',
      };
      final texts = <String, String Function(int)>{
        'schemes before one authority': (n) =>
            '${'a://' * (n ~/ 4)}u:$secret@h',
        'URLs side by side': (n) => 'pgsql://u:$secret@h' * (n ~/ 20),
        'URLs with a port, a password last': (n) =>
            '${'x://h:1/' * (n ~/ 8)}u:$secret@h',
        'URLs with a path, a password last': (n) =>
            '${'a://b/' * (n ~/ 6)}c:$secret@h',
        'schemes in a pair': (n) =>
            'https://h/p?next=${'a://' * (n ~/ 4)}&token=$secret',
        'URLs split by `;`': (n) =>
            '${'x://a/b:c@d;' * (n ~/ 12)}x://a/app:$secret@h',
      };
      urls.forEach((name, build) => onePass(name, build, redactUrl));
      texts.forEach(
        (name, build) => onePass('$name, in text', build, redactUrlInText),
      );
    });
  });

  test('nothing to mask: the URL is returned as it is', () {
    for (final url in [
      'pgsql://u@h/db', // user info without a password
      'pgsql://h:5432/db', // a port, no user info
      'sqlite::memory:',
      'sqlite:///srv/app.sqlite',
      'not a url',
      '',
    ]) {
      expect(redactUrlPassword(url), url, reason: url);
    }
  });

  test('loneUserIsPassword masks a user info without `:`', () {
    expect(
      redactUrlPassword('redis://$secret@h', loneUserIsPassword: true),
      'redis://***@h',
    );
    expect(
      redactUrlPassword('redis://h:6379', loneUserIsPassword: true),
      'redis://h:6379',
    );
  });

  test('callers keep their own exception for a name outside ASCII', () async {
    // Each message quotes the URL through the redactor, which must not
    // throw an ArgumentError in its place.
    expect(
      () => Env.fromMap({'U': 'mailto:x?café=1&token=$secret'}).url('U'),
      throwsA(
        isA<EnvException>().having(
          (e) => e.message,
          'message',
          allOf(contains('café=1&token=***'), isNot(contains(secret))),
        ),
      ),
    );
    expect(
      () => ConnectionConfig.fromUrl('pgsql://u:$secret@[::1/db?café=1'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(contains('u:***@[::1/db?café=1'), isNot(contains(secret))),
        ),
      ),
    );
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'UPSTREAM_URL': 'http://u:$secret@[::1/legacy?café=1',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(web: (router) {})
        .withUpstream()
        .create();
    Object? error;
    try {
      await app.boot();
    } on Object catch (e) {
      error = e;
    }
    expect(error, isA<ConfigException>());
    expect('$error', contains('http://u:***@[::1/legacy?café=1'));
  });

  test(
    'a malformed UPSTREAM_URL stops the boot without its password',
    () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'UPSTREAM_URL': 'http://u:$secret@[::1/legacy?token=$secret',
          })
          .withLogLevel(LogLevel.critical)
          .withRouting(web: (router) {})
          .withUpstream()
          .create();
      Object? error;
      try {
        await app.boot();
      } on Object catch (e) {
        error = e;
      }
      expect(error, isA<ConfigException>());
      expect('$error', isNot(contains(secret)));
      expect('$error', contains('http://u:***@[::1/legacy'));
    },
  );
}

/// What it takes here and now to look through [n] characters for the schemes
/// of URLs, [times] over.
Duration _looks(int times, int n) {
  final text = 'a://' * (n ~/ 4);
  final scheme = RegExp('([a-z]+)://');
  int once() {
    final time = OwnTime();
    var found = 0;
    for (final match in scheme.allMatches(text)) {
      found += match[1]!.length;
    }
    expect(found, n ~/ 4);
    return time.elapsedMicroseconds;
  }

  final fastest = [for (var i = 0; i < 4; i++) once()].reduce(min);
  return Duration(microseconds: times * fastest);
}
