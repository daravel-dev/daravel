import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The forms applications log (#1035): percent-encoded nested URLs, a
/// password with a space, webhook URLs whose path is the secret.
void main() {
  const secret = 'S3cr3tPW';

  /// Both functions give [expected] for [url].
  void both(String url, String expected) {
    expect(redactUrl(url), expected, reason: 'redactUrl $url');
    expect(redactUrlInText(url), expected, reason: 'redactUrlInText $url');
  }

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
