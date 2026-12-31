@Tags(['security'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'jwks_support.dart';

/// How long a [JwksVerifier] trusts a key set and on whose behalf, what the
/// presets require beyond the signature, and what a caller can tell apart.
void main() {
  final uri = Uri.parse('https://issuer.example/tenant-7/jwks');
  late Duration elapsed;
  late DateTime now;
  late int fetches;
  late List<Object?> served;
  late Map<String, String> headers;
  Future<ClientResponse> Function()? answer;

  setUp(() {
    elapsed = Duration.zero;
    now = testNow;
    fetches = 0;
    served = [rsaJwk()];
    headers = {'cache-control': 'max-age=3600'};
    answer = null;
  });

  /// Both clocks forward.
  void pass(Duration duration) {
    elapsed += duration;
    now = now.add(duration);
  }

  Future<ClientResponse> fetch(Uri _) async {
    fetches++;
    return await answer?.call() ??
        ClientResponse.fake({'keys': served}, headers: headers);
  }

  JwksVerifier verifier({
    Duration maxStale = const Duration(days: 1),
    Duration refetchInterval = const Duration(minutes: 1),
    FutureOr<void> Function(JwtClaims claims)? validate,
  }) => JwksVerifier(
    uri,
    issuers: const {'https://issuer.example'},
    audience: 'my-app',
    maxStale: maxStale,
    refetchInterval: refetchInterval,
    validate: validate,
    clock: () => now,
    elapsed: () => elapsed,
    fetch: fetch,
  );

  /// Verifies for 30 days, so that only the keys can go out of date.
  final lasting = tokenOf(
    claims: claimsOf({'exp': secondsAt(const Duration(days: 30))}),
  );

  group('validate', () {
    test('an asynchronous refusal refuses the token', () async {
      for (final validate in <FutureOr<void> Function(JwtClaims)>[
        (_) => throw const JwtException('Not a member.'),
        (_) async => throw const JwtException('Not a member.'),
        (_) async {
          await pumpEventQueue();
          throw const JwtException('Not a member.');
        },
      ]) {
        await expectLater(
          verifier(validate: validate).verify(tokenOf()),
          refused('Not a member.'),
        );
      }
    });

    test('the claims are returned once it has finished', () async {
      final gate = Completer<void>();
      var done = false;
      final verified = verifier(validate: (_) => gate.future)
          .verify(tokenOf())
          .whenComplete(() => done = true);
      await pumpEventQueue();
      expect(done, isFalse);
      gate.complete();
      expect((await verified).subject, 'user-1');
    });
  });

  group('flush', () {
    test('nothing of a fetch from before it is kept or waited for', () async {
      final v = verifier();
      final old = Completer<ClientResponse>();
      answer = () => old.future;
      final before = v.verify(tokenOf());
      await pumpEventQueue();
      expect(fetches, 1);

      // The key is withdrawn at the provider, and the verifier flushed.
      v.flush();
      served = [rsaJwk(kid: 'k2')];
      answer = null;
      await expectLater(
        v.verify(tokenOf()),
        refused('No key matches the token.'),
      );
      expect(fetches, 2, reason: 'it did not join the fetch from before');

      // The answer from before arrives, with the key.
      old.complete(
        ClientResponse.fake(
          {
            'keys': [rsaJwk()],
          },
          headers: {'cache-control': 'max-age=86400'},
        ),
      );
      await expectLater(before, refused('No key matches the token.'));
      await expectLater(
        v.verify(tokenOf()),
        refused('No key matches the token.'),
      );
      final k2 = tokenOf(header: {'alg': 'RS256', 'kid': 'k2'});
      expect((await v.verify(k2)).subject, 'user-1');
    });

    test('nor the failure of one', () async {
      final v = verifier();
      final gate = Completer<void>();
      answer = () async {
        await gate.future;
        throw StateError('too late');
      };
      final before = v.verify(tokenOf());
      await pumpEventQueue();
      v.flush();
      answer = null;
      expect((await v.verify(tokenOf())).subject, 'user-1');
      gate.complete();
      expect((await before).subject, 'user-1');
      // A failed state would refresh in the background from here on.
      served = [rsaJwk(kid: 'k2')];
      pass(const Duration(minutes: 60));
      await expectLater(
        v.verify(lasting),
        refused('No key matches the token.'),
      );
      expect(fetches, 3);
    });

    test('called over and over, it holds up no verification', () async {
      final v = verifier();
      final gates = <Completer<ClientResponse>>[];
      answer = () {
        gates.add(Completer<ClientResponse>());
        return gates.last.future;
      };
      Object? error;
      unawaited(
        v
            .verify(tokenOf())
            .then<void>((_) {}, onError: (Object e) => error = e),
      );
      // Each fetch ends after a flush made while it ran.
      for (var round = 1; round <= 10 && error == null; round++) {
        await pumpEventQueue();
        v.flush();
        gates.last.complete(ClientResponse.fake({'keys': served}));
        await pumpEventQueue();
      }
      expect(error, isA<JwtKeysUnavailableException>());
      expect(fetches, 3);
      // Left alone, the next one succeeds.
      answer = null;
      expect((await v.verify(tokenOf())).subject, 'user-1');
    });
  });

  group('lifetime', () {
    Future<void> livesFor(
      Duration lifetime,
      Map<String, String> response,
    ) async {
      headers = response;
      final v = verifier();
      await v.verify(lasting);
      fetches = 0;
      pass(lifetime - const Duration(seconds: 1));
      await v.verify(lasting);
      expect(fetches, 0, reason: '$response lives for $lifetime');
      pass(const Duration(seconds: 1));
      await v.verify(lasting);
      expect(fetches, 1, reason: '$response lives for $lifetime');
    }

    test('Age is part of max-age', () async {
      const minute = Duration(minutes: 1);
      for (final (age, lifetime) in [
        ('600', const Duration(minutes: 50)),
        ('3599', minute),
        ('3600', minute),
        ('99999999999999999999', minute),
        ('0', const Duration(hours: 1)),
        ('nonsense', const Duration(hours: 1)),
        ('-600', const Duration(hours: 1)),
      ]) {
        await livesFor(lifetime, {
          'cache-control': 'public, max-age=3600',
          'age': age,
        });
      }
    });

    test('Expires counts where there is no max-age', () async {
      String at(Duration offset) => HttpDate.format(testNow.add(offset));
      const minute = Duration(minutes: 1);
      const hour = Duration(hours: 1);
      for (final (response, lifetime) in [
        ({'expires': at(hour * 2), 'date': at(Duration.zero)}, hour * 2),
        // From Date, whatever the clock here says; from now without one.
        ({'expires': at(hour * 9), 'date': at(hour * 6)}, hour * 3),
        // Older than its Date says it was made, by the clock here: a cache on
        // the way that sent no Age (RFC 9111 §4.2.3).
        ({'expires': at(-hour), 'date': at(-hour * 2)}, minute),
        ({'expires': at(hour), 'date': at(-hour)}, hour),
        (
          {'date': at(-minute * 20), 'cache-control': 'max-age=3600'},
          minute * 40,
        ),
        (
          {
            'date': at(-minute * 20),
            'cache-control': 'max-age=3600',
            'age': '1800',
          },
          minute * 30,
        ),
        ({'expires': at(hour * 2)}, hour * 2),
        ({'expires': at(hour * 2), 'date': 'nonsense'}, hour * 2),
        (
          {
            'expires': at(hour * 2),
            'date': at(Duration.zero),
            'cache-control': 'public',
            'age': '1800',
          },
          const Duration(minutes: 90),
        ),
        ({'expires': at(hour * 999), 'date': at(Duration.zero)}, hour * 24),
        // Past, or no date at all: stale already (RFC 9111 §5.3).
        ({'expires': at(-hour), 'date': at(Duration.zero)}, minute),
        ({'expires': '0'}, minute),
        ({'expires': '-1'}, minute),
        ({'expires': ''}, minute),
        // max-age, no-store and no-cache win.
        (
          {'expires': at(hour * 2), 'cache-control': 'max-age=600'},
          minute * 10,
        ),
        ({'expires': '0', 'cache-control': 'max-age=600'}, minute * 10),
        ({'expires': at(hour * 2), 'cache-control': 'no-store'}, minute),
      ]) {
        elapsed = Duration.zero;
        now = testNow;
        await livesFor(lifetime, response);
      }
    });

    test('a refetchInterval beyond the longest life is refused', () {
      JwksVerifier with_(Duration interval) =>
          verifier(refetchInterval: interval);
      expect(with_(1.days).refetchInterval, 1.days);
      expect(
        () => with_(const Duration(days: 1, microseconds: 1)),
        throwsArgumentError,
      );
      expect(() => with_(Duration.zero), throwsArgumentError);
    });

    test('is not measured with the wall clock', () async {
      answer = null;
      final v = verifier(maxStale: Duration.zero);
      await v.verify(lasting);
      answer = () async => ClientResponse.fake('', status: 503);
      pass(const Duration(hours: 1));
      final unavailable = throwsA(isA<JwtKeysUnavailableException>());
      await expectLater(v.verify(lasting), unavailable);
      // The clock of the machine is set back, before the keys' time was up.
      for (final back in [5.seconds, 1.hours]) {
        now = testNow.add(const Duration(hours: 1)).subtract(back);
        await expectLater(v.verify(lasting), unavailable);
      }
    });

    test(
      'goes on while the machine sleeps and its timer stands still',
      () async {
        // Only the wall clock moves.
        Future<void> sleeps(Duration duration) async => now = now.add(duration);
        final v = verifier();
        await v.verify(lasting);
        await sleeps(const Duration(minutes: 59));
        await v.verify(lasting);
        expect(fetches, 1);
        // The key is withdrawn meanwhile, and refused once the hour is over.
        served = [rsaJwk(kid: 'k2')];
        await sleeps(const Duration(minutes: 1));
        await expectLater(
          v.verify(lasting),
          refused('No key matches the token.'),
        );
        expect(fetches, 2);

        // So are keys past maxStale while the provider is down.
        served = [rsaJwk()];
        final other = verifier();
        await other.verify(lasting);
        answer = () async => ClientResponse.fake('', status: 503);
        await sleeps(const Duration(hours: 25));
        await expectLater(
          other.verify(lasting),
          throwsA(isA<JwtKeysUnavailableException>()),
        );
      },
    );

    test('a clock set forward during the fetch and back after it prolongs '
        'no life while the machine runs', () async {
      final v = verifier(maxStale: Duration.zero);
      // Set forward by a year during the fetch, and back after it.
      answer = () async {
        now = now.add(const Duration(days: 365));
        return ClientResponse.fake({'keys': served}, headers: headers);
      };
      await v.verify(
        tokenOf(
          claims: claimsOf({'exp': secondsAt(const Duration(days: 999))}),
        ),
      );
      now = testNow;
      answer = () async => ClientResponse.fake('', status: 503);
      pass(const Duration(hours: 1));
      await expectLater(
        v.verify(lasting),
        throwsA(isA<JwtKeysUnavailableException>()),
      );
    });

    test('a set past maxStale is dropped for good', () async {
      final v = verifier(maxStale: 1.hours);
      await v.verify(lasting);
      answer = () async => ClientResponse.fake('', status: 503);
      pass(const Duration(hours: 1));
      expect((await v.verify(lasting)).subject, 'user-1');
      pass(const Duration(hours: 1));
      final unavailable = throwsA(isA<JwtKeysUnavailableException>());
      await expectLater(v.verify(lasting), unavailable);
      // Even if the source of elapsed time were to go back.
      elapsed = const Duration(minutes: 90);
      await expectLater(v.verify(lasting), unavailable);
    });

    test('no-store and no-cache mean the shortest one', () async {
      for (final value in [
        'no-store',
        'no-cache',
        'No-Cache, max-age=3600',
        'max-age=3600,no-store',
        'max-age=-5',
        'max-age=soon',
        'max-age',
      ]) {
        await livesFor(const Duration(minutes: 1), {'cache-control': value});
      }
      // On a header line of its own.
      final v = verifier();
      answer = () async => ClientResponse(
        200,
        '{"keys": []}',
        headers: Headers()
          ..add('cache-control', 'max-age=3600')
          ..add('cache-control', 'no-store'),
      );
      served = [];
      await expectLater(v.verify(lasting), refused());
      fetches = 0;
      pass(const Duration(minutes: 1));
      await expectLater(v.verify(lasting), refused());
      expect(fetches, 1);
      answer = null;
      served = [rsaJwk()];
      // Not a directive of that name.
      await livesFor(const Duration(hours: 1), {
        'cache-control': 'x-no-store, max-age=3600',
      });
    });
  });

  test('unavailable keys are told apart from a refused token', () async {
    final v = verifier();
    await expectLater(
      v.verify(tokenOf(sign: (_) => List.filled(256, 1))),
      throwsA(
        allOf(isA<JwtException>(), isNot(isA<JwtKeysUnavailableException>())),
      ),
    );
    v.flush();
    answer = () async => ClientResponse.fake('', status: 503);
    await expectLater(
      v.verify(tokenOf()),
      throwsA(isA<JwtKeysUnavailableException>()),
    );
    // Code written for JwtException refuses the token.
    expect(const JwtKeysUnavailableException('x'), isA<JwtException>());
  });

  group('algorithms', () {
    JwksVerifier only(Set<JwtAlgorithm> algorithms) => JwksVerifier(
      uri,
      issuers: const {'https://issuer.example'},
      audience: 'my-app',
      algorithms: algorithms,
      clock: () => now,
      elapsed: () => elapsed,
      fetch: fetch,
    );

    test('a token of another one is refused before any fetch', () async {
      await expectLater(
        only({JwtAlgorithm.es256}).verify(tokenOf()),
        refused('Unsupported or missing alg header.'),
      );
      expect(fetches, 0);
      expect(
        (await only({JwtAlgorithm.rs256}).verify(tokenOf())).subject,
        'user-1',
      );
    });

    test('a set with keys of others only is as good as empty', () async {
      final signer = await Ed25519JwtKey.generate(kid: 'ed');
      final token = await JwtCodec(
        keys: [signer],
        clock: () => now,
      ).sign(claimsOf());
      final v = only({JwtAlgorithm.eddsa});
      await expectLater(v.verify(token), refused('No key matches the token.'));
      // Asked again after 5 seconds, not a minute.
      served = [
        {
          'kty': 'OKP',
          'crv': 'Ed25519',
          'x': encode64(signer.publicKey),
          'kid': 'ed',
        },
      ];
      pass(const Duration(seconds: 5));
      expect((await v.verify(token)).subject, 'user-1');
    });

    test('hs256 or none at all is an ArgumentError', () {
      expect(() => only({}), throwsArgumentError);
      expect(
        () => only({JwtAlgorithm.rs256, JwtAlgorithm.hs256}),
        throwsArgumentError,
      );
      expect(verifier().algorithms, {
        JwtAlgorithm.rs256,
        JwtAlgorithm.es256,
        JwtAlgorithm.eddsa,
      });
    });
  });

  group('containers', () {
    Future<Application> application(List<Object?> keys, Records records) async {
      final app = Application.configure().withEnv(const {
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
      }).create();
      await app.boot();
      addTearDown(app.shutdown);
      app.container.instance<Logger>(Logger(handlers: [records]));
      await app.run(() async {
        Http.fake({
          'issuer.example/*': (ClientRequest _) {
            fetches++;
            return keys.isEmpty
                ? ClientResponse.fake('', status: 503)
                : ClientResponse.fake({'keys': keys});
          },
        });
      });
      return app;
    }

    test('one verifier keeps the keys of each apart', () async {
      final v = JwksVerifier(
        uri,
        issuers: const {'https://issuer.example'},
        audience: 'my-app',
        clock: () => now,
        elapsed: () => elapsed,
      );
      final (logA, logB, logC) = (Records(), Records(), Records());
      final a = await application([rsaJwk()], logA);
      final b = await application([rsaJwk(kid: 'k2')], logB);
      final c = await application([], logC);

      Future<JwtClaims> verify() => v.verify(tokenOf());
      expect((await a.run(verify)).subject, 'user-1');
      await expectLater(b.run(verify), refused('No key matches the token.'));
      await expectLater(c.run(verify), refused());
      expect((await a.run(verify)).subject, 'user-1');
      expect(fetches, 3, reason: 'each container asked its own provider once');
      expect(logA.messages, isEmpty);
      expect(logB.messages, isEmpty);
      expect(logC.messages.single, contains('answered 503'));
    });

    test('a fetch from before a flush logs nothing', () async {
      final records = Records();
      final app = await application([rsaJwk()], records);
      final gate = Completer<void>();
      final v = verifier();
      answer = () async {
        await gate.future;
        return ClientResponse.fake('', status: 503);
      };
      final before = app.run(() => v.verify(tokenOf()));
      await pumpEventQueue();
      v.flush();
      answer = null;
      gate.complete();
      expect((await before).subject, 'user-1');
      expect(records.messages, isEmpty);
    });

    test('the shared fetch runs outside the request that started it', () async {
      final app = await application([rsaJwk()], Records());
      Scope? scope;
      Container? container;
      Object? value;
      final v = JwksVerifier(
        uri,
        issuers: const {'https://issuer.example'},
        audience: 'my-app',
        clock: () => now,
        elapsed: () => elapsed,
        fetch: (_) async {
          container = Container.current;
          scope = Container.current.currentScope;
          value = Zone.current[#tenant];
          return ClientResponse.fake({'keys': served});
        },
      );
      await app.container.runScoped(
        'request',
        (_) => runZoned(
          () => v.verify(tokenOf()),
          zoneValues: {#tenant: 'the first request'},
        ),
      );
      expect(container, same(app.container));
      expect(scope, isNull);
      expect(value, isNull);
    });
  });

  group('JwksVerifier.firebase', () {
    Map<String, Object?> firebase([Map<String, Object?> extra = const {}]) =>
        claimsOf({
          'iss': 'https://securetoken.google.com/demo-app',
          'aud': 'demo-app',
          'sub': 'uid',
          'auth_time': secondsAt(const Duration(minutes: -1)),
          ...extra,
        });
    JwksVerifier verifier() => JwksVerifier.firebase(
      'demo-app',
      fetch: fetch,
      clock: () => now,
      elapsed: () => elapsed,
    );
    Future<void> refuses(
      Map<String, Object?> claims, {
      Map<String, Object?> header = const {'alg': 'RS256', 'kid': 'k1'},
    }) => expectLater(
      verifier().verify(tokenOf(header: header, claims: claims)),
      refused(),
      reason: '$header $claims',
    );

    test('needs a kid, although one key would fit', () async {
      expect(
        (await verifier().verify(tokenOf(claims: firebase()))).subject,
        'uid',
      );
      await refuses(firebase(), header: {'alg': 'RS256'});
      served = [rsaJwk(kid: '')];
      await refuses(firebase(), header: {'alg': 'RS256', 'kid': ''});
    });

    test('takes RS256 only, whatever the set holds', () async {
      final signer = await Ed25519JwtKey.generate(kid: 'ed');
      served = [
        {
          'kty': 'OKP',
          'crv': 'Ed25519',
          'x': encode64(signer.publicKey),
          'kid': 'ed',
        },
      ];
      final token = await JwtCodec(
        keys: [signer],
        clock: () => now,
      ).sign(firebase());
      await expectLater(verifier().verify(token), refused());
      await expectLater(
        JwksVerifier.google(
          'demo-app',
          fetch: fetch,
          clock: () => now,
          elapsed: () => elapsed,
        ).verify(
          await JwtCodec(
            keys: [signer],
            clock: () => now,
          ).sign({...firebase(), 'iss': 'accounts.google.com'}),
        ),
        refused(),
      );
    });

    test('aud is the project itself, not a list that holds it', () async {
      await refuses(
        firebase({
          'aud': ['demo-app'],
        }),
      );
      await refuses(
        firebase({
          'aud': ['demo-app', 'other'],
        }),
      );
    });

    test('auth_time is a date in the past, 30 seconds allowed', () async {
      final late = firebase({'auth_time': secondsAt(30.seconds)});
      expect((await verifier().verify(tokenOf(claims: late))).subject, 'uid');
      for (final value in <Object?>[
        secondsAt(31.seconds),
        // Times 1000, these wrap around to the past in 64 bits.
        1 << 62,
        9223372036854775807,
        9223372036854776,
        1e300,
        -1,
        -1e300,
        '1',
        true,
        null,
      ]) {
        await refuses(firebase({'auth_time': value}));
      }
    });
  });

  test('JwksVerifier.google needs a sub that is a text', () async {
    final v = JwksVerifier.google(
      'my-app',
      fetch: fetch,
      clock: () => now,
      elapsed: () => elapsed,
    );
    Map<String, Object?> google(Object? sub) =>
        claimsOf({'iss': 'accounts.google.com', 'sub': sub});
    expect((await v.verify(tokenOf(claims: google('1')))).subject, '1');
    for (final sub in <Object?>[
      '',
      7,
      ['1'],
      {'id': '1'},
      true,
      null,
    ]) {
      await expectLater(
        v.verify(tokenOf(claims: google(sub))),
        refused(),
        reason: '$sub',
      );
    }
  });

  test('JwksVerifier.google takes the client id as aud, not a list that '
      'holds it', () async {
    final v = JwksVerifier.google(
      'my-app',
      fetch: fetch,
      clock: () => now,
      elapsed: () => elapsed,
    );
    String google(Object? aud) => tokenOf(
      claims: claimsOf({'iss': 'https://accounts.google.com', 'aud': aud}),
    );
    expect((await v.verify(google('my-app'))).subject, 'user-1');
    for (final aud in <Object?>[
      ['my-app'],
      ['my-app', 'other'],
      ['other', 'my-app'],
    ]) {
      await expectLater(
        v.verify(google(aud)),
        refused('Invalid audience.'),
        reason: '$aud',
      );
    }
  });

  group('the key set', () {
    test('its size is counted in bytes', () async {
      // 200,000 characters, 600,000 bytes.
      answer = () async => ClientResponse.fake({
        'keys': [rsaJwk()],
        'note': '\u20ac' * 200000,
      });
      await expectLater(verifier().verify(tokenOf()), refused());
    });

    test('an empty one withdraws the keys and is asked for again', () async {
      final v = verifier();
      await v.verify(lasting);
      for (final keys in <List<Object?>>[
        [],
        [
          {'kty': 'oct', 'k': 'AAAA', 'kid': 'k1'},
          rsaJwk(extra: {'use': 'enc'}),
        ],
      ]) {
        served = keys;
        pass(const Duration(hours: 1));
        await expectLater(
          v.verify(lasting),
          refused('No key matches the token.'),
        );
        fetches = 0;
        pass(const Duration(seconds: 4));
        await expectLater(v.verify(lasting), refused());
        expect(fetches, 0);
        // The provider is itself again: 5 seconds, not a minute.
        served = [rsaJwk()];
        pass(const Duration(seconds: 1));
        expect((await v.verify(lasting)).subject, 'user-1');
      }
    });

    test('the keys read from one cannot be changed', () async {
      final signer = await Ed25519JwtKey.generate(kid: 'ed');
      final set = JsonWebKeySet.fromJson({
        'keys': [
          {
            'kty': 'OKP',
            'crv': 'Ed25519',
            'x': encode64(signer.publicKey),
            'kid': 'ed',
          },
        ],
      });
      final key = set.keys.single as Ed25519JwtKey;
      expect(() => key.publicKey[0] ^= 1, throwsUnsupportedError);
      expect(key.publicKey, signer.publicKey);

      // Nor through the list a set is made of.
      final bytes = [...signer.publicKey];
      final made =
          JsonWebKeySet([
                Ed25519JwtKey(publicKey: bytes, seed: signer.seed, kid: 'ed'),
              ]).keys.single
              as Ed25519JwtKey;
      bytes[0] ^= 1;
      expect(made.publicKey, signer.publicKey);
      expect(made.canSign, isFalse);
    });

    test('one made by hand holds public keys only', () {
      expect(
        () => JsonWebKeySet([HmacJwtKey.fromString('x' * 32)]),
        throwsArgumentError,
      );
    });
  });

  test('errors and logs name the origin of the provider only', () async {
    final app = Application.configure().withEnv(const {
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
    }).create();
    await app.boot();
    addTearDown(app.shutdown);
    final records = Records();
    app.container.instance<Logger>(Logger(handlers: [records]));
    for (final error in <Object>[
      ConnectionException('Could not reach https://x/hunter2: hunter2'),
      ConnectionException('hunter2', isTimeout: true),
      StateError('hunter2'),
      const FormatException('hunter2'),
      TimeoutException('hunter2'),
    ]) {
      String? message;
      try {
        await app.run(
          () => JwksVerifier(
            Uri.parse(
              'https://hunter2:hunter2@issuer.example:8443/hunter2'
              '?q=hunter2#hunter2',
            ),
            issuers: const {'https://issuer.example'},
            audience: 'my-app',
            fetch: (_) async => throw error,
          ).verify(tokenOf()),
        );
      } on JwtException catch (e) {
        message = e.message;
      }
      for (final text in [message, records.messages.last]) {
        expect(text, contains('https://issuer.example:8443 '));
        expect(text, isNot(contains('hunter2')));
      }
    }
    expect(records.messages, hasLength(5));
    for (final url in [
      'http://issuer.example/hunter2?q=hunter2#hunter2',
      'ftp://hunter2@issuer.example/hunter2',
      'hunter2',
    ]) {
      expect(
        () => JwksVerifier(Uri.parse(url), issuers: const {}, audience: null),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'text',
            isNot(contains('hunter2')),
          ),
        ),
      );
    }
  });
}
