@Tags(['security'])
library;

import 'dart:async';
import 'dart:io';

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

  test('an unknown kid is not refused while the refetch fails', () async {
    final v = verifier();
    await v.verify(lasting);
    final k2 = tokenOf(header: {'alg': 'RS256', 'kid': 'k2'});
    // The set was just read: the provider has no such key.
    await expectLater(v.verify(k2), refused('No key matches the token.'));

    // The key may have been published since, and cannot be asked for: the
    // request that finds out, those within the interval, and the next try.
    answer = down;
    elapsed += const Duration(minutes: 1);
    for (final wait in const [0, 1, 60]) {
      elapsed += Duration(seconds: wait);
      await expectLater(v.verify(k2), unavailable, reason: '+$wait s');
      await pumpEventQueue();
    }
    expect(fetches, 3);
    // Tokens of the key held pass, and a forged one is known to be forged.
    expect((await v.verify(lasting)).subject, 'user-1');
    await expectLater(
      v.verify(tokenOf(sign: (_) => List.filled(256, 1))),
      refused('Invalid signature.'),
    );

    // The provider is back, first without the key, then with it.
    answer = null;
    elapsed += const Duration(minutes: 1);
    await expectLater(v.verify(k2), refused());
    await pumpEventQueue();
    await expectLater(v.verify(k2), refused('No key matches the token.'));
    served = [rsaJwk(), rsaJwk(kid: 'k2')];
    elapsed += const Duration(minutes: 1);
    expect((await v.verify(k2)).subject, 'user-1');
  });

  test('with keys held, an unknown kid does not wait for a provider that '
      'hangs', () async {
    final v = verifier();
    await v.verify(lasting);
    final k2 = tokenOf(
      header: {'alg': 'RS256', 'kid': 'k2'},
      claims: claimsOf({'exp': secondsAt(const Duration(days: 30))}),
    );
    answer = down;
    elapsed += const Duration(hours: 1);
    await expectLater(v.verify(k2), unavailable);
    expect(fetches, 2);

    final hangs = Completer<ClientResponse>();
    answer = () => hangs.future;
    elapsed += const Duration(minutes: 1);
    for (var i = 0; i < 3; i++) {
      final verified = v.verify(k2);
      expect(await atOnce(verified), isTrue, reason: 'request $i');
      await expectLater(verified, unavailable);
    }
    expect(await atOnce(v.verify(lasting)), isTrue);
    expect(fetches, 3, reason: 'one retry, in the background');

    // What it brings in the end is there for the requests after it.
    hangs.complete(
      ClientResponse.fake({
        'keys': [rsaJwk(), rsaJwk(kid: 'k2')],
      }),
    );
    await pumpEventQueue();
    expect((await v.verify(k2)).subject, 'user-1');
    expect(fetches, 3);
  });

  test('without an application the log says so, and what to do', () async {
    expect(Container.currentOrNull, isNull);
    // Not runZoned: the fetch runs in a zone of its own.
    final lines = _Lines();
    IOOverrides.global = lines;
    addTearDown(() => IOOverrides.global = null);
    await expectLater(
      JwksVerifier(
        Uri.parse('https://issuer.example/hunter2?key=hunter2'),
        issuers: const {'https://issuer.example'},
        audience: 'my-app',
        clock: () => testNow,
        elapsed: () => elapsed,
      ).verify(tokenOf()),
      unavailable,
    );
    expect(
      lines.written.single,
      allOf(
        startsWith(
          'The JSON Web Key Set of https://issuer.example could not be loaded: '
          'no application is active here',
        ),
        contains('app.run'),
        contains('fetch:'),
        isNot(contains('hunter2')),
      ),
    );
  });

  test('a logger that cannot be built does not hide the failure', () async {
    final container = Container()
      ..singleton<Logger>((_) => throw StateError('hunter2: no log channel'));
    final lines = _Lines();
    IOOverrides.global = lines;
    addTearDown(() => IOOverrides.global = null);
    answer = down;
    final v = verifier();
    await expectLater(container.runBound(() => v.verify(lasting)), unavailable);
    expect(
      lines.written.single,
      allOf(
        contains('https://issuer.example could not be loaded: it answered 503'),
        endsWith('(The logger failed too: StateError.)'),
      ),
    );
    // Nor does it end the retries.
    answer = null;
    elapsed += const Duration(seconds: 5);
    await container
        .runBound(() => v.verify(lasting))
        .then<void>((_) {}, onError: (_) {});
    await pumpEventQueue();
    final claims = await container.runBound(() => v.verify(lasting));
    expect(claims.subject, 'user-1');
  });
}

/// Standard error, line by line.
final class _Lines extends IOOverrides {
  final List<String> written = [];

  @override
  Stdout get stderr => _Out(written);
}

final class _Out implements Stdout {
  _Out(this.written);

  final List<String> written;

  @override
  void writeln([Object? object = '']) => written.add('$object');

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}
