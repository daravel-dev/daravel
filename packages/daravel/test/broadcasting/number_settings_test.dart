import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  for (final (name, bad) in [
    // The database was asked without a pause: 24 000 queries a second.
    ('REVERB_SCALING_POLL', '0'),
    ('REVERB_PULSE_INGEST_INTERVAL', '0'),
    ('REVERB_PULSE_INGEST_INTERVAL', '-1'),
    // As in an entry of REVERB_APPS, which refuses them too.
    ('REVERB_APP_RATE_LIMIT_DECAY_SECONDS', '0'),
    ('REVERB_APP_ACTIVITY_TIMEOUT', '0'),
  ]) {
    test('$name=$bad is refused by name', () {
      expect(
        () => BroadcastConfig.fromEnv(Env.fromMap({name: bad})),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('got "$bad"')),
          ),
        ),
      );
    });
  }

  test('the least of each is taken', () {
    final config = BroadcastConfig.fromEnv(
      Env.fromMap(const {
        'REVERB_SCALING_POLL': '1ms',
        'REVERB_PULSE_INGEST_INTERVAL': '1',
        'REVERB_APP_RATE_LIMIT_DECAY_SECONDS': '1',
        'REVERB_APP_ACTIVITY_TIMEOUT': '1',
      }),
    );
    expect(config.scalingPoll, const Duration(milliseconds: 1));
    expect(config.pulseIngestInterval, const Duration(seconds: 1));
    expect(config.rateLimitDecay, const Duration(seconds: 1));
    expect(config.activityTimeout, 1);
  });
}
