@Tags(['security'])
library;

import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'jwks_support.dart';

/// How soon a [JwksVerifier] sees that the provider changed its keys, while
/// tokens with made-up key names arrive all the time, and how often those
/// make it ask. The clock is the application's ([Clock]).
void main() {
  late int fetches;
  late List<Object?> served;
  late Future<ClientResponse> Function()? answer;

  setUp(() {
    Clock.travelTo(testNow);
    fetches = 0;
    served = [rsaJwk()];
    answer = null;
  });
  tearDown(Clock.restore);

  JwksVerifier verifier({
    Duration refetchInterval = const Duration(minutes: 1),
  }) => JwksVerifier(
    Uri.parse('https://issuer.example/jwks'),
    issuers: const {'https://issuer.example'},
    audience: 'my-app',
    refetchInterval: refetchInterval,
    // Nothing passes but the clock that the tests set.
    elapsed: () => Duration.zero,
    fetch: (_) async {
      fetches++;
      return await answer?.call() ?? ClientResponse.fake({'keys': served});
    },
  );

  String named(String kid) => tokenOf(header: {'alg': 'RS256', 'kid': kid});
  String forged(String kid) =>
      tokenOf(header: {'alg': 'RS256', 'kid': kid}, sign: (_) => const [1]);
  void at(int seconds) =>
      Clock.travelTo(testNow.add(Duration(seconds: seconds)));

  /// A token with a made-up key name in each second of [from] to [to].
  Future<void> flood(JwksVerifier v, int from, int to) async {
    for (var second = from; second < to; second++) {
      at(second);
      await expectLater(v.verify(forged('made-up-$second')), refused());
      await pumpEventQueue();
    }
  }

  test('a new key is seen within 10 seconds, made-up ones or not', () async {
    final v = verifier();
    await v.verify(tokenOf());
    await flood(v, 0, 61);
    served = [rsaJwk(), rsaJwk(kid: 'k2')];
    await flood(v, 61, 71);
    expect((await v.verify(named('k2'))).subject, 'user-1');
  });

  test('so is a second change within the same minute', () async {
    final v = verifier();
    await v.verify(tokenOf());
    for (final (second, kid) in const [(10, 'k2'), (20, 'k3')]) {
      served = [rsaJwk(kid: kid)];
      at(second);
      expect((await v.verify(named(kid))).subject, 'user-1', reason: kid);
    }
    expect(fetches, 3);
  });

  test('a provider that answers without the new key at first is asked '
      'again', () async {
    final v = verifier();
    await v.verify(tokenOf());
    at(10);
    await expectLater(v.verify(named('k2')), refused());
    served = [rsaJwk(), rsaJwk(kid: 'k2')];
    at(19);
    await expectLater(v.verify(named('k2')), refused());
    at(20);
    expect((await v.verify(named('k2'))).subject, 'user-1');
    expect(fetches, 3);
  });

  test('no more often while the provider is down', () async {
    final v = verifier();
    await v.verify(tokenOf());
    answer = () async => ClientResponse.fake('', status: 503);
    await flood(v, 0, 60);
    expect(fetches, 6);
    // Back, with a new key: the next try finds it.
    answer = null;
    served = [rsaJwk(), rsaJwk(kid: 'k2')];
    await flood(v, 60, 61);
    expect((await v.verify(named('k2'))).subject, 'user-1');
  });

  test('a slow answer is waited for by all, and counts from its end', () async {
    final v = verifier();
    await v.verify(tokenOf());
    final gate = Completer<ClientResponse>();
    answer = () => gate.future;
    at(10);
    final waiting = [for (var i = 0; i < 5; i++) v.verify(forged('slow-$i'))];
    final refusals = [
      for (final verified in waiting) expectLater(verified, refused()),
    ];
    await pumpEventQueue();
    at(18);
    gate.complete(ClientResponse.fake({'keys': served}));
    await Future.wait(refusals);
    answer = null;
    await flood(v, 18, 28);
    expect(fetches, 2);
    await flood(v, 28, 29);
    expect(fetches, 3);
  });

  test('tokens of the keys held ask for nothing', () async {
    final v = verifier();
    for (var second = 0; second < 120; second++) {
      at(second);
      await v.verify(tokenOf());
    }
    expect(fetches, 1);
  });

  test('the gap is a sixth of refetchInterval, 5 seconds at least, and never '
      'above it', () async {
    for (final (interval, gap) in const [
      (Duration(minutes: 10), 100),
      (Duration(seconds: 12), 5),
      (Duration(seconds: 2), 2),
    ]) {
      fetches = 0;
      at(0);
      final v = verifier(refetchInterval: interval);
      await v.verify(tokenOf());
      await flood(v, 0, gap);
      expect(fetches, 1, reason: '$interval');
      await flood(v, gap, gap + 1);
      expect(fetches, 2, reason: '$interval');
    }
  });
}
