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

  group('a password with a space in text', () {
    test('of a scheme that is not of the web is masked to its `@`', () {
      for (final scheme in [
        'postgres',
        'mysql',
        'redis',
        'amqp',
        'git+https',
      ]) {
        expect(
          redactUrlInText(
            'connection failed: $scheme://app:correct $secret@db.internal/shop',
          ),
          'connection failed: $scheme://app:***@db.internal/shop',
        );
      }
      for (final (text, expected) in [
        (
          'redis://:one two $secret@h:6379/0 refused',
          'redis://:***@h:6379/0 refused',
        ),
        ('mysql://u:pa/x\t$secret@h/db', 'mysql://u:***@h/db'),
        // The pairs of the URL after the space are read as well.
        (
          'pgsql://u:one $secret@h/db?sslpassword=$secret&x=1 end',
          'pgsql://u:***@h/db?sslpassword=***&x=1 end',
        ),
        (
          'https://a/?next=pgsql://u:one $secret@h/db',
          'https://a/?next=pgsql://u:***@h/db',
        ),
        (
          'a pgsql://u:one $secret@h/db b mysql://v:two $secret@i/db c',
          'a pgsql://u:***@h/db b mysql://v:***@i/db c',
        ),
        // Under a sensitive name the whole value goes.
        (
          'https://a/?dsn=pgsql://u:one $secret@h/db&x=1',
          'https://a/?dsn=***&x=1',
        ),
        ('pgsql://u:1one $secret@h/db', 'pgsql://u:***@h/db'),
        ('pgsql://u:one $secret@x@h/db', 'pgsql://u:***@h/db'),
      ]) {
        expect(redactUrlInText(text), expected, reason: text);
      }
    });

    test('is looked for within the line and before the next URL only', () {
      for (final text in [
        'pgsql://u:one\nmail ops@example.com',
        'pgsql://u:one\r\nmail ops@example.com',
        'pgsql://u:one two\nmail ops@db/x',
        'pgsql://u:one two\r\nmail ops@db/x',
        'pgsql://u:one two, see https://h/files/a@2x.png',
      ]) {
        expect(redactUrlInText(text), text);
      }
    });

    test('a line about a URL and an address is left whole', () {
      for (final text in [
        // The colon is a port's, whatever punctuation closes the phrase.
        "Cannot connect to 'mysql://db:3306', Access denied for user "
            "'app'@'10.0.0.5' (using password: YES)",
        "'mysql://db:3306' refused deploy@box:22",
        '(redis://cache:6379), ask ops@example.com',
        'Could not connect to `redis://cache:6379` - ask ops@example.com',
        'Could not connect to `redis://cache:6379` - ask deploy@box:22',
        '**redis://cache:6379** is down, see deploy@box:22',
        '_redis://cache:6379_ is down, see deploy@box:22',
        'redis://cache:6379… see deploy@box:22',
        'redis://cache:6379- see deploy@box:22',
        // Not a port, but no password either.
        'REDIS_URL must look like redis://host:port (now: empty). '
            'Contact support@example.com',
        'sqlite://:memory: opened; contact admin@example.com',
        'file://C:/Users/x/a.txt missing, mail admin@example.com',
        'file://C:/Users/x/a.txt missing on deploy@box:22',
        // What follows the `@` could be a server, the words before it are a
        // sentence.
        'redis://host:port is wrong, ask deploy@box:22',
        'redis://host:port (empty) on deploy@box:22',
        'redis://host:port - see deploy@box:22',
        'redis://host:port is wrong: deploy@box/srv',
        "redis://host:port refused 'app'@box:22",
        'redis://host:port refused <deploy@box:22>',
        for (final phrase in [
          '[down]', '(down)', '*down*', '_down_', '`down`', "'down'", //
          '“down”', '‘down’', 'down!', 'down?', '– down', '— down', '… down',
        ])
          'redis://host:port $phrase for deploy@box:22',
        // A path or a variable after the `:`.
        r'file://C:\data\app.db locked by svc@db01:1433',
        r'redis://$HOST:$PORT unreachable from worker@node-3:6379',
        // A name that starts with `@`, and a version.
        'git://host:org/repo.git cloned for @acme/web',
        'docker://nginx:latest react@18.2.0',
        // The words could be a password, what follows the `@` is an address.
        'redis://host:port refused ask ops@example.com',
        'redis://host:port ops@example.com',
        'redis://host:port ops@example.com.',
        'redis://host:port ops@example.com: urgent',
        'redis://host:port ops@example.com? yes',
        'redis://host:port refused for root@localhost',
        'redis://host:port refused for root@10.0.0.5',
        "redis://host:port for app@'10.0.0.5'",
      ]) {
        expect(redactUrlInText(text), text);
      }
    });

    test('is masked before what can only be a server', () {
      for (final (text, expected) in [
        ('pgsql://u:a b $secret@h:5432 x', 'pgsql://u:***@h:5432 x'),
        ('pgsql://u:a b $secret@db.x.com/s', 'pgsql://u:***@db.x.com/s'),
        ('pgsql://u:a b $secret@db.x.com?a=1', 'pgsql://u:***@db.x.com?a=1'),
        ('pgsql://u:a b $secret@[::1]:5432/s', 'pgsql://u:***@[::1]:5432/s'),
        ('pgsql://u:a b $secret@/s?host=/run', 'pgsql://u:***@/s?host=/run'),
        ('pgsql://u:a  b\t$secret@h_1/s', 'pgsql://u:***@h_1/s'),
        ('pgsql://u:a b $secret@x@h/s', 'pgsql://u:***@h/s'),
        ('pgsql://u:a b $secret@:5432/s', 'pgsql://u:***@:5432/s'),
        // A bare name or IP address, after one space.
        ('pgsql://u:one $secret@db refused', 'pgsql://u:***@db refused'),
        ("'pgsql://u:one $secret@db', x", "'pgsql://u:***@db', x"),
        ('pgsql://u:one $secret@10.0.0.5', 'pgsql://u:***@10.0.0.5'),
        // The full stop of the sentence is no part of the host.
        ('pgsql://u:one $secret@10.0.0.5.', 'pgsql://u:***@10.0.0.5.'),
        (
          'pgsql://u:one $secret@10.0.0.5. Retrying',
          'pgsql://u:***@10.0.0.5. Retrying',
        ),
        ('pgsql://u:one $secret@db.', 'pgsql://u:***@db.'),
        ('pgsql://u:one $secret@[::1]', 'pgsql://u:***@[::1]'),
      ]) {
        expect(redactUrlInText(text), expected, reason: text);
      }
    });

    test('a port, a finished URL or a web URL is left whole', () {
      for (final text in [
        'redis://cache:6379 refused, ask ops@example.com',
        'redis://cache:6379, ask ops@example.com',
        '(redis://cache:6379): ask ops@example.com',
        'redis://cache: refused, ask ops@example.com',
        "'redis://cache': ask ops@example.com",
        'mongodb://a:27017,b:27017/db is down, ask ops@example.com',
        'pgsql://db.internal:5432/shop refused, ask ops@example.com',
        'pgsql://[::1]:5432/shop refused, ask ops@example.com',
        'pgsql://db.internal/shop refused, ask ops@example.com',
        'https://a/?n=redis://cache:6379&page=2 failed for ops@example.com',
        'https://h:8080/a failed for ops@example.com',
        'sqlite:///srv/a:b.sqlite failed for ops@example.com',
      ]) {
        expect(redactUrlInText(text), text);
      }
      expect(
        redactUrlInText('pgsql://u:$secret@h/db failed for ops@example.com'),
        'pgsql://u:***@h/db failed for ops@example.com',
      );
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
        (
          'https://discord.com/API/Webhooks/1/$secret',
          'https://discord.com/API/Webhooks/***',
        ),
        (
          'https://hooks%2Eslack.com/services/$secret',
          'https://hooks%2Eslack.com/***',
        ),
        // User info that runs past the authority: the host is after it.
        (
          'https://u:pa/ss@hooks.slack.com/services/T0/$secret',
          'https://u:***@hooks.slack.com/***',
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
      // An encoded `://` before it hides that host once the user is masked.
      expect(
        redactUrl('https://a/r/https://%3A%2F%2F:/@hooks.slack.com/s/$secret'),
        'https://a/r/https://***/***',
      );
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
      for (final (entry, url, expected) in [
        ('localhost', 'http://localhost:80/$secret', 'http://localhost:80/***'),
        ('a_b.x/my hooks/', 'http://a_b.x/my%20hooks/$secret', null),
        ('h.x/v*/in/', 'http://h.x/v12/in/$secret', 'http://h.x/v12/in/***'),
        ('H.x/In:', 'http://h.x/in:$secret', 'http://h.x/in:***'),
      ]) {
        expect(
          redactUrl(url, secretPaths: [entry]),
          expected ?? 'http://a_b.x/my%20hooks/***',
        );
      }
    });

    test('an entry that could never match is refused', () {
      for (final entry in [
        'https://chat.example.com/hooks/',
        '//chat.example.com/hooks/',
        'chat.example.com:8443/hooks/',
        'user@chat.example.com/hooks/',
        '*.example.com/hooks/',
        '.example.com/hooks/',
        'chat.example.com./hooks/',
        '[::1]/hooks/',
        ' chat.example.com/hooks/',
        '/hooks/',
        '',
        'chat.example.com/hooks/?token=',
        'chat.example.com/hooks/#',
        'chat.example.com/my%20hooks/',
        'chat.example.com/café/',
        'chat.example.com//hooks/',
        // A `*` is one segment, so this would show what it stands for.
        'chat.example.com/hooks/*',
        'chat.example.com/hooks/*x/',
      ]) {
        for (final redact in [redactUrl, redactUrlInText]) {
          expect(
            // Whatever the text, so a wrong entry is seen at once.
            () => redact('no URL', secretPaths: [...secretUrlPaths, entry]),
            throwsA(
              isA<ArgumentError>()
                  .having((e) => e.name, 'name', 'secretPaths')
                  .having(
                    (e) => '${e.message}',
                    'message',
                    allOf(
                      startsWith('entry ${secretUrlPaths.length} '),
                      contains('chat.example.com/hooks/'),
                    ),
                  ),
            ),
            reason: entry,
          );
        }
      }
    });
  });

  test('the documented limits stay as documented', () {
    // Each is left on purpose; a change here is a decision.
    for (final text in [
      'https://a/?next=${encode(encode(encode('https://u:$secret@h')))}',
      'https://a/?state=${encode('{"token":"$secret"}')}',
      'https://a/?next=https%3A%2F%2Fu%3Apa&$secret%40h',
      'pgsql://u:1234 $secret@h',
      // Digits, then punctuation: a port and what closes the phrase.
      'pgsql://u:1,abc $secret@h/db',
      'pgsql://u:12;ab $secret@h/db',
      'pgsql://u:1234! $secret@h/db',
      'pgsql://u:1-a $secret@h/db',
      'pgsql://u: $secret@h',
      'pgsql://u:/one $secret@h/db',
      'pgsql://u:?one $secret@h/db',
      'pgsql://u:#one $secret@h/db',
      r'pgsql://u:\one S3cr3tPW@h/db',
      r'pgsql://u:$one S3cr3tPW@h/db',
      // What cuts a text besides a space, and a list of bare hosts.
      'pgsql://u:o{ne $secret@h/db',
      'pgsql://u:one "$secret@h/db',
      'mongodb://u:one two $secret@a,b/db',
      // Punctuation beside a space: a sentence.
      'pgsql://u:one, $secret@h/db',
      'pgsql://u:one ($secret@h/db',
      // An e-mail address or `user@machine`, as far as the text says.
      'pgsql://u:one $secret@db.example.com',
      'pgsql://u:one two $secret@h',
      // An encoded path that does not start with `/`.
      'https://h/?next=${encode('reset?token=$secret')}',
      'redis://one $secret@h',
      'https://u:one $secret@h',
    ]) {
      expect(redactUrlInText(text), text);
    }
    expect(
      redactUrlInText('pgsql://u:p@x $secret@h'),
      'pgsql://u:***@x $secret@h',
    );
  });

  group('an image for a dense screen after a port', () {
    test('is no password', () {
      for (final url in [
        'https://cdn.example.com:8443/logo@2x.png',
        'http://localhost:3000/logo@3x.JPG?v=2#top',
        'https://[::1]:8443/logo@2x.webp',
        'https://a/r/https://cdn:8443/logo@2x.png',
        'https://a/?img=https://cdn:8443/logo@2x.png',
        'https://a/?img=${encode('https://cdn:8443/logo@2x.png')}&page=2',
      ]) {
        both(url, url);
        expect(redactUrlPassword(url), url);
      }
    });

    test('whatever else may be a password stays masked', () {
      for (final (url, expected) in [
        ('redis://my:1234/logo@2x.png', 'redis://my:***@2x.png'),
        ('https://h:8443/$secret@2x.png/a', 'https://h:***@2x.png/a'),
        ('https://h:8443/$secret@2x.zip', 'https://h:***@2x.zip'),
        ('https://h:8443/$secret@cdn2x.png', 'https://h:***@cdn2x.png'),
        ('https://h:8443/$secret@2x.png@h2/x', 'https://h:***@h2/x'),
        ('https://h:8443/$secret@2x.png?a@h2', 'https://h:***@2x.png?a@h2'),
        ('https://h:123456/$secret@2x.png', 'https://h:***@2x.png'),
      ]) {
        both(url, expected);
        expect(redactUrlPassword(url), expected);
      }
    });
  });

  test('what a mask uncovers is masked too, up to four times', () {
    // Each `@et=://` hides the next pair until the one before it is masked.
    String text(int pairs) => '?pa://ss:@et=${'@et=://' * pairs}@word=$secret';
    for (final pairs in [0, 1]) {
      expect(redactUrl(text(pairs)), '?pa://ss:***@word=***');
    }
    // The documented limit, which keeps the time linear.
    expect(redactUrl(text(2)), '?pa://ss:***@et=:***@word=$secret');
    expect(redactUrl(redactUrl(text(2))), '?pa://ss:***@word=***');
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
