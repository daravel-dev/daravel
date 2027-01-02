import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  const blanks = ['', '  ', 'null', '(null)'];

  // The .env.example of Laravel 9 and 10 has `PUSHER_HOST=`.
  test('an empty PUSHER_HOST, _SCHEME or _APP_CLUSTER is the default', () {
    for (final name in ['PUSHER_HOST', 'PUSHER_SCHEME', 'PUSHER_APP_CLUSTER']) {
      for (final blank in blanks) {
        final config = BroadcastConfig.fromEnv(
          Env.fromMap({'BROADCAST_CONNECTION': 'pusher', name: blank}),
        );
        expect(
          (config.scheme, config.host, config.port),
          ('https', 'api-mt1.pusher.com', 443),
          reason: '$name="$blank"',
        );
      }
    }
  });

  test('a secret that is null is none, not the text "null"', () {
    final config = BroadcastConfig.fromEnv(
      Env.fromMap({'REVERB_APP_KEY': 'key', 'REVERB_APP_SECRET': 'null'}),
    );
    expect(config.appSecret, isEmpty);
  });

  test('servers with an empty REVERB_SERVER_ID do not share a name', () {
    for (final blank in blanks) {
      expect(
        BroadcastConfig.fromEnv(Env.fromMap({'REVERB_SERVER_ID': blank}))
            .serverId,
        isNull,
        reason: '"$blank"',
      );
    }
  });
}
