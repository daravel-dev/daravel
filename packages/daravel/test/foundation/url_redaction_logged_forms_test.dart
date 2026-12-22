import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The forms applications log (#1035): percent-encoded nested URLs, a
/// password with a space, webhook URLs whose path is the secret.
void main() {
  const secret = 'S3cr3tPW';
  String encode(String text) => Uri.encodeQueryComponent(text);

  /// Both functions give [expected] for [url].
  void both(String url, String expected) {
    expect(redactUrl(url), expected, reason: 'redactUrl $url');
    expect(redactUrlInText(url), expected, reason: 'redactUrlInText $url');
  }

  group('a percent-encoded nested URL', () {
    test('with something to mask is masked whole', () {
      for (final nested in [
        'https://admin:$secret@db.internal/shop',
        'pgsql://u:pa&$secret@h/db',
        'pgsql://u:pa/$secret@h/db',
        'redis://:$secret@h',
        'https://other/cb?token=$secret',
        'https://other/cb?page=1&api_key=$secret#top',
        'https://other/cb#access_token=$secret',
        'https://h/x/app:$secret@files/a.jpg',
        'https://a/?next=https://u:$secret@h/x',
        '//u:$secret@h/x',
        '/reset?token=$secret',
        'see https://u:$secret@h/x',
      ]) {
        for (final (once, note) in [
          (encode(nested), 'encoded'),
          (encode(encode(nested)), 'encoded twice'),
          (encode(nested).toLowerCase().replaceAll('s3cr3tpw', secret), 'a-f'),
        ]) {
          expect(once, isNot(contains('://')), reason: note);
          both('https://a/login?next=$once', 'https://a/login?next=***');
          both(
            'https://a/login?page=1&next=$once&x=2#top',
            'https://a/login?page=1&next=***&x=2#top',
          );
          both('https://a/#next=$once&x=2', 'https://a/#next=***&x=2');
          both('https://a/?x=1;next=$once', 'https://a/?x=1;next=***');
          for (final out in [
            redactUrl('https://a/?$once&x=2'),
            redactUrlInText('https://a/?$once&x=2'),
          ]) {
            expect(out, isNot(contains(secret)));
            expect(out, endsWith('***&x=2'));
          }
          both('https://a/r/$once/x?y=1', 'https://a/r/***/x?y=1');
        }
      }
    });

    test('encoded in part, or in each of two nested URLs', () {
      for (final value in [
        'https:%2F%2Fu%3A$secret%40h',
        'https%3A//u:$secret@h',
        'https://u%3A$secret%40h/x',
        'https%3A%2F%2Fu%253A$secret%2540h',
        encode('https://a/?next=${encode('https://u:$secret@h')}'),
        // A `;` or `=` left raw is part of the value.
        'https%3A%2F%2Fu%3Apa;$secret%40h',
        'https%3A%2F%2Fu%3Apa%40x;$secret%40h',
        'https%3A%2F%2Fu%3A$secret==%40h',
      ]) {
        final url = 'https://a/?next=$value&page=2';
        for (final out in [redactUrl(url), redactUrlInText(url)]) {
          expect(out, isNot(contains(secret)), reason: url);
          expect(out, endsWith('&page=2'), reason: url);
        }
      }
      // An `=` of the nested URL left raw: the URL stands in the "name".
      final url = 'https://a/?${encode('https://u:$secret@h/?x')}=1&page=2';
      both(url, 'https://a/?***&page=2');
    });

    test('a user without a password is masked in text only', () {
      final url = 'https://a/?next=${encode('redis://$secret@cache:6379')}';
      expect(redactUrl(url), url);
      expect(redactUrlInText(url), 'https://a/?next=***');
      expect(redactUrl(url, loneUserIsPassword: true), url);
    });

    test('that holds no secret stays, byte for byte', () {
      for (final nested in [
        'https://app.example.com/a?page=2&email=a@b.com',
        'https://cdn.example.com:8443/files/a@2x.png',
        'https://h:8080',
        'pgsql://db.example.com/shop',
        'https://[::1]:8080/x?email=a@b.com#top',
        '/orders?page=2',
        '//cdn.example.com/a.png',
        'https://h/;contact=ops@example.com',
        '100% https://h/ café 日本',
      ]) {
        for (final value in [encode(nested), encode(encode(nested))]) {
          for (final url in [
            'https://a/login?next=$value&x=1',
            'https://a/r/$value/x',
          ]) {
            both(url, url);
          }
        }
      }
    });

    test('a raw nested URL keeps its host when only its password is '
        'encoded', () {
      both(
        'https://a/?dsn_=pgsql://u:p%40$secret@h/db&page=2',
        'https://a/?dsn_=***&page=2',
      );
      both(
        'https://a/?next=pgsql://u:p%40$secret@h/db&page=2',
        'https://a/?next=pgsql://u:***@h/db&page=2',
      );
      both('pgsql://u:pa%3A%2F%2F$secret@h/db', 'pgsql://u:***@h/db');
    });

    test('malformed escapes never throw, and hide nothing', () {
      for (final value in [
        '%',
        '%3A%2F%2',
        '%3A%2F%2F%',
        'https%3A%2F%2F%E9%ZZ%C3%28',
        '%FF%FE%3A%2F%2F%00',
      ]) {
        final url = 'https://a/?next=$value&page=2';
        both(url, url);
      }
      both(
        'https://a/?next=https%3A%2F%2Fu%3A%E9%ZZ$secret%40h',
        'https://a/?next=***',
      );
    });
  });

  group('an encoded `=` inside a name', () {
    test('does not hide it', () {
      for (final (url, expected) in [
        ('https://h/?passwo%3Drd=$secret', 'https://h/?passwo%3Drd=***'),
        (
          'https://h/?passwo%3drd=$secret&a=1',
          'https://h/?passwo%3drd=***&a=1',
        ),
        ('https://h/?ke%3Dy=$secret', 'https://h/?ke%3Dy=***'),
        ('https://h/?%3Dkey=$secret', 'https://h/?%3Dkey=***'),
        ('https://h/?user[k%3Dey]=$secret', 'https://h/?user[k%3Dey]=***'),
        ('https://h/#to%3Dk%3Den=$secret', 'https://h/#to%3Dk%3Den=***'),
      ]) {
        both(url, expected);
      }
      both('https://h/?pa%3Dge=1&a%3Db=c', 'https://h/?pa%3Dge=1&a%3Db=c');
    });
  });

  group('a webhook URL whose path is the secret', () {
    test('is masked after the known part of its path', () {
      for (final (url, expected) in [
        (
          'https://hooks.slack.com/services/T0/B0/$secret',
          'https://hooks.slack.com/***',
        ),
        (
          'https://hooks.slack.com/workflows/T0/A0/1/$secret',
          'https://hooks.slack.com/***',
        ),
        (
          'https://discord.com/api/webhooks/123/$secret?wait=true',
          'https://discord.com/api/webhooks/***?wait=true',
        ),
        (
          'https://ptb.discord.com/api/v10/webhooks/123/$secret/messages/9',
          'https://ptb.discord.com/api/v10/webhooks/***',
        ),
        (
          'https://discordapp.com/api/webhooks/123/$secret',
          'https://discordapp.com/api/webhooks/***',
        ),
        (
          'https://api.telegram.org/bot12:$secret/sendMessage',
          'https://api.telegram.org/bot***',
        ),
        (
          'https://api.telegram.org/file/bot12:$secret/photos/a.jpg',
          'https://api.telegram.org/file/bot***',
        ),
        // However the host and the path are written.
        (
          'HTTPS://Hooks.Slack.COM.:443//services/$secret',
          'HTTPS://Hooks.Slack.COM.:443//***',
        ),
        (
          'https://u:$secret@hooks.slack.com/services/$secret',
          'https://u:***@hooks.slack.com/***',
        ),
        (
          'https://api.telegram.org/%62ot12:$secret/x',
          'https://api.telegram.org/%62ot***',
        ),
        // Nested in a path or a query, raw or encoded.
        (
          'https://proxy/r/https://hooks.slack.com/services/$secret',
          'https://proxy/r/https://hooks.slack.com/***',
        ),
        (
          'https://a/?url=https://hooks.slack.com/services/T0/$secret&page=2',
          'https://a/?url=https://hooks.slack.com/***&page=2',
        ),
        (
          'https://a/?url=${encode('https://discord.com/api/webhooks/1/$secret')}&page=2',
          'https://a/?url=***&page=2',
        ),
      ]) {
        both(url, expected);
      }
      expect(
        redactUrl('//hooks.slack.com/services/$secret'),
        '//hooks.slack.com/***',
      );
      expect(
        redactUrlInText(
          'POST https://hooks.slack.com/services/T0/$secret failed',
        ),
        'POST https://hooks.slack.com/*** failed',
      );
    });

    test('other URLs of these hosts, and hosts like them, stay', () {
      for (final url in [
        'https://hooks.slack.com/',
        'https://hooks.slack.com',
        'https://slack.com/api/chat.postMessage',
        'https://discord.com/api/v10/channels/1/messages',
        'https://discord.com/api/webhooks',
        'https://discord.com/channels/1/2',
        'https://core.telegram.org/bots/api',
        'https://api.telegram.org/',
        'https://nothooks.slack.com.example/services/T0/B0/x',
        'https://mydiscord.com/api/webhooks/1/x',
        'https://h/discord.com/api/webhooks/1/x',
        'https://h/?host=hooks.slack.com/services/x',
      ]) {
        both(url, url);
      }
    });

    test('an application adds its own', () {
      const paths = [
        ...secretUrlPaths,
        'chat.example.com/in/*/',
        'hook.example.org',
      ];
      for (final (url, expected) in [
        (
          'https://chat.example.com/in/7/$secret',
          'https://chat.example.com/in/7/***',
        ),
        (
          'https://hook.example.org/$secret?x=1',
          'https://hook.example.org/***?x=1',
        ),
        (
          'https://hooks.slack.com/services/$secret',
          'https://hooks.slack.com/***',
        ),
        ('https://chat.example.com/in/7', 'https://chat.example.com/in/7'),
        (
          'https://a/?u=${encode('https://hook.example.org/$secret')}',
          'https://a/?u=***',
        ),
      ]) {
        expect(redactUrl(url, secretPaths: paths), expected);
        expect(redactUrlInText(url, secretPaths: paths), expected);
      }
      const url = 'https://hooks.slack.com/services/x';
      expect(redactUrl(url, secretPaths: const []), url);
    });
  });

  test('a text masked twice stays the same', () {
    for (final url in [
      'https://[::1]:8443/a@$secret@b',
      'https://a/?next=https%3A%2F%2Fu%3A$secret%40h',
      'pgsql://u:one $secret@h/db?token=$secret',
      'https://a/?token=x://y&z#@h',
      'https://h/a:$secret@c/app:x@f',
    ]) {
      final whole = redactUrl(url, loneUserIsPassword: true);
      expect(redactUrl(whole, loneUserIsPassword: true), whole);
      expect(redactUrl(redactUrl(url)), redactUrl(url));
      expect(redactUrlInText(redactUrlInText(url)), redactUrlInText(url));
    }
  });
}
