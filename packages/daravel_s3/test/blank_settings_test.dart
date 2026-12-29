import 'package:daravel/daravel.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

/// `AWS_ENDPOINT=` in `.env`, or `${AWS_SESSION_TOKEN:-}` in a compose file:
/// there, and not set.
void main() {
  S3Disk disk(Map<String, String> env) => S3Disk.fromConfig(
    's3',
    S3Config.fromEnv(
      Env.fromMap({
        'AWS_ACCESS_KEY_ID': 'AKID',
        'AWS_SECRET_ACCESS_KEY': 'secret',
        'AWS_BUCKET': 'b',
        ...env,
      }),
    ),
  );

  test('a blank endpoint is that of AWS', () {
    expect(
      disk({'AWS_ENDPOINT': ''}).url('a.png'),
      'https://b.s3.us-east-1.amazonaws.com/a.png',
    );
  });

  test('a blank region is the default one', () {
    expect(
      disk({'AWS_DEFAULT_REGION': ''}).url('a.png'),
      'https://b.s3.us-east-1.amazonaws.com/a.png',
    );
  });

  test('a blank public URL is that of the bucket', () {
    expect(
      disk({'AWS_URL': ''}).url('a.png'),
      'https://b.s3.us-east-1.amazonaws.com/a.png',
    );
  });

  test('a blank session token is not sent', () {
    final url = disk({'AWS_SESSION_TOKEN': ''}).temporaryUrl(
      'a.png',
      expiration: Clock.now().add(const Duration(minutes: 5)),
    );
    expect(url, isNot(contains('X-Amz-Security-Token')));
  });
}
