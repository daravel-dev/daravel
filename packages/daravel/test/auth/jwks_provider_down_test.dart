@Tags(['security'])
library;

import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'jwks_support.dart';

/// What the callers of a [JwksVerifier] wait for and are told while the
/// provider of the keys does not answer, and once it does again.
void main() {
  late Duration elapsed;
  late int fetches;
  late List<Object?> served;
  late Future<ClientResponse> Function()? answer;

  setUp(() {
    elapsed = Duration.zero;
    fetches = 0;
    served = [rsaJwk()];
    answer = null;
  });

  JwksVerifier verifier() => JwksVerifier(
    Uri.parse('https://issuer.example/jwks'),
    issuers: const {'https://issuer.example'},
    audience: 'my-app',
    clock: () => testNow.add(elapsed),
    elapsed: () => elapsed,
    fetch: (_) async {
      fetches++;
      return await answer?.call() ?? ClientResponse.fake({'keys': served});
    },
  );

  final lasting = tokenOf(
    claims: claimsOf({'exp': secondsAt(const Duration(days: 30))}),
  );
  final unavailable = throwsA(isA<JwtKeysUnavailableException>());
  Future<ClientResponse> down() async => ClientResponse.fake('', status: 503);

  /// Whether [verified] ends without the provider answering.
  Future<bool> atOnce(Future<Object?> verified) async {
    var done = false;
    unawaited(
      verified.then<void>((_) => done = true, onError: (_) => done = true),
    );
    await pumpEventQueue();
    return done;
  }

  test('with no keys held, only the first fetch is waited for', () async {
    final v = verifier();
    answer = down;
    await expectLater(v.verify(lasting), unavailable);

    // The next one hangs, as a provider that takes no connections does.
    final hangs = Completer<ClientResponse>();
    answer = () => hangs.future;
    elapsed += const Duration(seconds: 5);
    for (var i = 0; i < 3; i++) {
      final verified = v.verify(lasting);
      expect(await atOnce(verified), isTrue, reason: 'request $i');
      await expectLater(verified, unavailable);
    }
    expect(fetches, 2, reason: 'one retry, in the background');

    // Its answer is taken by the requests after it.
    hangs.complete(ClientResponse.fake({'keys': served}));
    await pumpEventQueue();
    expect((await v.verify(lasting)).subject, 'user-1');
    expect(fetches, 2);
  });

  test('requests that meet the first fetch wait for it', () async {
    final v = verifier();
    final gate = Completer<ClientResponse>();
    answer = () => gate.future;
    final verified = [for (var i = 0; i < 3; i++) v.verify(lasting)];
    expect(await atOnce(Future.any(verified)), isFalse);
    gate.complete(ClientResponse.fake({'keys': served}));
    for (final claims in await Future.wait(verified)) {
      expect(claims.subject, 'user-1');
    }
    expect(fetches, 1);
  });
}
