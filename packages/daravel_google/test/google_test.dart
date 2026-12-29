// ignore_for_file: invalid_use_of_internal_member

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_google/daravel_google.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';

/// A throwaway RSA key, made for the run (no key file in the repository).
AsymmetricKeyPair<RSAPublicKey, RSAPrivateKey> _keyPair() {
  final seed = Random.secure();
  final random = FortunaRandom()
    ..seed(
      KeyParameter(
        Uint8List.fromList([for (var i = 0; i < 32; i++) seed.nextInt(256)]),
      ),
    );
  return (RSAKeyGenerator()..init(
        ParametersWithRandom(
          RSAKeyGeneratorParameters(BigInt.from(65537), 1024, 64),
          random,
        ),
      ))
      .generateKeyPair();
}

/// [key] as Google writes it in a key file: PEM PKCS#8 `PRIVATE KEY`.
String _pkcs8Pem(RSAPrivateKey key) {
  final d = key.privateExponent!;
  final p = key.p!;
  final q = key.q!;
  final rsa = ASN1Sequence(
    elements: [
      ASN1Integer(BigInt.zero),
      ASN1Integer(key.modulus),
      ASN1Integer(key.publicExponent),
      ASN1Integer(d),
      ASN1Integer(p),
      ASN1Integer(q),
      ASN1Integer(d % (p - BigInt.one)),
      ASN1Integer(d % (q - BigInt.one)),
      ASN1Integer(q.modInverse(p)),
    ],
  );
  final info = ASN1Sequence(
    elements: [
      ASN1Integer(BigInt.zero),
      ASN1Sequence(
        elements: [
          ASN1ObjectIdentifier.fromIdentifierString('1.2.840.113549.1.1.1'),
          ASN1Null(),
        ],
      ),
      ASN1OctetString(octets: rsa.encode()),
    ],
  );
  final text = base64.encode(info.encode());
  final lines = [
    for (var i = 0; i < text.length; i += 64)
      text.substring(i, min(i + 64, text.length)),
  ];
  return '-----BEGIN PRIVATE KEY-----\n${lines.join('\n')}\n'
      '-----END PRIVATE KEY-----\n';
}

Map<String, Object?> _jwtPart(String part) =>
    jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(part))))
        as Map<String, Object?>;

void main() {
  revokedTests();
  final now = DateTime.utc(2026, 10, 28, 7, 30);
  setUp(() => Clock.fake(now));
  tearDown(Clock.restore);

  group('GoogleToken', () {
    // The array google/apiclient stores (`users.google_cred` in Laravel).
    final stored = {
      'access_token': 'ya29.access',
      'expires_in': 3599,
      'created': now.millisecondsSinceEpoch ~/ 1000 - 600,
      'refresh_token': '1//refresh',
      'scope': 'openid https://www.googleapis.com/auth/calendar',
      'token_type': 'Bearer',
    };

    test('reads and writes google/apiclient\'s JSON as it is', () {
      final token = GoogleToken.parse(jsonEncode(stored));
      expect(token.accessToken, 'ya29.access');
      expect(token.refreshToken, '1//refresh');
      expect(token.hasScope(GoogleScopes.calendar), isTrue);
      expect(token.expiresAt, now.add(const Duration(seconds: 2999)));
      expect(token.toJson(), stored);
      expect(jsonDecode(token.encode()), stored);
    });

    test('is expired a minute before it expires', () {
      final token = GoogleToken.fromJson(stored);
      expect(token.expired(), isFalse);
      Clock.travel(const Duration(seconds: 2950));
      expect(token.expired(), isTrue);
    });

    test('a refresh keeps the refresh token Google did not resend', () {
      final old = GoogleToken.fromJson(stored);
      final fresh = GoogleToken.fromResponse({
        'access_token': 'ya29.new',
        'expires_in': 3599,
        'token_type': 'Bearer',
      });
      final renewed = old.renewedBy(fresh);
      expect(renewed.accessToken, 'ya29.new');
      expect(renewed.refreshToken, '1//refresh');
      expect(renewed.created, now);
      expect(renewed.scopes, old.scopes);
    });
  });

  group('GoogleOAuth', () {
    late HttpClientFactory http;
    late HttpFake fake;
    late GoogleOAuth oauth;

    setUp(() {
      http = HttpClientFactory();
      fake = http.fake({
        GoogleOAuth.tokenEndpoint: (ClientRequest request) =>
            request.data()['refresh_token'] == 'revoked'
            ? Http.response({
                'error': 'invalid_grant',
                'error_description': 'Token has been expired or revoked.',
              }, 400)
            : Http.response({
                'access_token': 'ya29.new',
                'expires_in': 3599,
                'scope': GoogleScopes.calendar,
                'token_type': 'Bearer',
              }),
        GoogleOAuth.revocationEndpoint: Http.response(<String, Object?>{}),
      });
      oauth = GoogleOAuth(
        clientId: 'client.apps.googleusercontent.com',
        clientSecret: 'shh',
        redirectUri: 'https://app.test/google/callback',
        http: http,
      );
    });

    test('the consent URL asks for offline access', () {
      final url = oauth.authorizationUrl(
        scopes: [GoogleScopes.openid, GoogleScopes.calendar],
        state: 'csrf',
      );
      expect(url.origin, 'https://accounts.google.com');
      expect(url.queryParameters, {
        'client_id': 'client.apps.googleusercontent.com',
        'redirect_uri': 'https://app.test/google/callback',
        'response_type': 'code',
        'scope': 'openid https://www.googleapis.com/auth/calendar',
        'state': 'csrf',
        'access_type': 'offline',
        'prompt': 'consent',
        'include_granted_scopes': 'true',
      });
    });

    test('exchanges a code and refreshes, as forms', () async {
      final token = await oauth.exchangeCode('4/code');
      expect(token.accessToken, 'ya29.new');
      expect(token.created, now);
      final exchange = fake.recorded.single;
      expect(exchange.header('content-type'), contains('form-urlencoded'));
      expect(exchange.data(), {
        'grant_type': 'authorization_code',
        'code': '4/code',
        'redirect_uri': 'https://app.test/google/callback',
        'client_id': 'client.apps.googleusercontent.com',
        'client_secret': 'shh',
      });

      final stored = GoogleToken(
        accessToken: 'ya29.old',
        created: now.subtract(const Duration(hours: 2)),
        expiresIn: const Duration(hours: 1),
        refreshToken: '1//refresh',
      );
      final refreshed = await oauth.refresh(stored);
      expect(refreshed.accessToken, 'ya29.new');
      expect(refreshed.refreshToken, '1//refresh');
      expect(fake.recorded.last.data()['grant_type'], 'refresh_token');
    });

    test('a revoked refresh token is invalid_grant', () async {
      final revoked = GoogleToken(
        accessToken: 'ya29.old',
        created: now,
        expiresIn: Duration.zero,
        refreshToken: 'revoked',
      );
      await expectLater(
        oauth.refresh(revoked),
        throwsA(
          isA<GoogleException>()
              .having((e) => e.status, 'status', 400)
              .having((e) => e.reason, 'reason', 'invalid_grant'),
        ),
      );
    });

    test('revokes the refresh token', () async {
      await oauth.revoke(
        GoogleToken(
          accessToken: 'ya29.a',
          created: now,
          expiresIn: Duration.zero,
          refreshToken: '1//r',
        ),
      );
      expect(fake.recorded.single.data(), {'token': '1//r'});
    });

    test(
      'revokes a token that is gone already, and no other error passes',
      () async {
        // The user took the access away in their Google account, and then
        // presses "Disconnect" here.
        final token = GoogleToken(
          accessToken: 'ya29.a',
          created: now,
          expiresIn: Duration.zero,
          refreshToken: '1//r',
        );
        GoogleOAuth answering(Map<String, Object?> error, [int status = 400]) =>
            GoogleOAuth(
              clientId: 'id',
              clientSecret: 'shh',
              http: HttpClientFactory()
                ..fake({'*': Http.response(error, status)}),
            );
        await answering({
          'error': 'invalid_token',
          'error_description': 'Token expired or revoked',
        }).revoke(token);
        await expectLater(
          answering({'error': 'invalid_request'}).revoke(token),
          throwsA(isA<GoogleException>()),
        );
        // Google says it of a token with a 400: from a server that is in
        // trouble it does not mean that the access is gone.
        await expectLater(
          answering({'error': 'invalid_token'}, 503).revoke(token),
          throwsA(isA<GoogleException>()),
        );
      },
    );
  });

  group('GoogleServiceAccount', () {
    final keys = _keyPair();
    late HttpClientFactory http;
    late HttpFake fake;
    late GoogleServiceAccount account;

    setUp(() {
      http = HttpClientFactory();
      fake = http.fake({
        GoogleServiceAccount.defaultTokenUri: Http.response({
          'access_token': 'ya29.service',
          'expires_in': 3599,
          'token_type': 'Bearer',
        }),
      });
      account = GoogleServiceAccount.fromJson({
        'type': 'service_account',
        'project_id': 'demo',
        'private_key_id': 'kid-1',
        'private_key': _pkcs8Pem(keys.privateKey),
        'client_email': 'calendar@demo.iam.gserviceaccount.com',
        'token_uri': GoogleServiceAccount.defaultTokenUri,
      }, http: http);
    });

    test('signs an RS256 assertion (RFC 7523) the public key verifies', () {
      final jwt = account.assertion(
        scopes: [GoogleScopes.calendar],
        subject: 'guru@sekolah.sch.id',
      );
      final [header, claims, signature] = jwt.split('.');
      expect(_jwtPart(header), {'alg': 'RS256', 'typ': 'JWT', 'kid': 'kid-1'});
      final iat = now.millisecondsSinceEpoch ~/ 1000;
      expect(_jwtPart(claims), {
        'iss': 'calendar@demo.iam.gserviceaccount.com',
        'scope': GoogleScopes.calendar,
        'aud': 'https://oauth2.googleapis.com/token',
        'iat': iat,
        'exp': iat + 3600,
        'sub': 'guru@sekolah.sch.id',
      });
      final verifier = RSASigner(SHA256Digest(), '0609608648016503040201')
        ..init(false, PublicKeyParameter<RSAPublicKey>(keys.publicKey));
      expect(
        verifier.verifySignature(
          utf8.encode('$header.$claims'),
          RSASignature(base64Url.decode(base64Url.normalize(signature))),
        ),
        isTrue,
      );
    });

    test('concurrent calls share one token fetch', () async {
      final credentials = ServiceAccountCredentials(
        account,
        scopes: const [GoogleScopes.calendar],
      );
      final tokens = await Future.wait([
        credentials.accessToken(),
        credentials.accessToken(),
        credentials.accessToken(),
      ]);
      expect(tokens, ['ya29.service', 'ya29.service', 'ya29.service']);
      expect(fake.recorded, hasLength(1), reason: 'one assertion, one fetch');
      expect(await credentials.accessToken(), 'ya29.service');
      expect(fake.recorded, hasLength(1), reason: 'still valid');
    });

    test('credentials are held for the subjects used last', () {
      const max = ServiceAccountCredentialsCache.maxCredentials;
      final cache = ServiceAccountCredentialsCache(account);
      ServiceAccountCredentials of(int user) =>
          cache.of(scopes: const ['a', 'b'], subject: 'user$user@x.test');
      final first = of(0);
      final second = of(1);
      for (var user = 2; user < max; user++) {
        of(user);
      }
      expect(cache.size, max);
      expect(of(0), same(first));
      of(max);
      expect(cache.size, max);
      expect(of(0), same(first), reason: 'used after the second');
      expect(of(1), isNot(same(second)), reason: 'unused for the longest');
    });

    test('gets a token with the jwt-bearer grant', () async {
      final token = await account.token(scopes: [GoogleScopes.calendar]);
      expect(token.accessToken, 'ya29.service');
      final sent = fake.recorded.single.data();
      expect(sent['grant_type'], 'urn:ietf:params:oauth:grant-type:jwt-bearer');
      expect((sent['assertion']! as String).split('.'), hasLength(3));
    });

    test('reads a PKCS#1 key and a key with escaped newlines', () {
      final pem = _pkcs8Pem(keys.privateKey);
      expect(
        GoogleServiceAccount.parsePrivateKey(pem.replaceAll('\n', r'\n'))
            .modulus,
        keys.privateKey.modulus,
      );
      expect(
        () => GoogleServiceAccount.fromJson({'type': 'authorized_user'}),
        throwsA(isA<ConfigException>()),
      );
    });
  });

  group('credentials', () {
    test('a user token refreshes once for calls at the same time', () async {
      final http = HttpClientFactory();
      final fake = http.fake({
        GoogleOAuth.tokenEndpoint: Http.response({
          'access_token': 'ya29.new',
          'expires_in': 3599,
        }),
      });
      final stored = <GoogleToken>[];
      final credentials = UserCredentials(
        GoogleToken(
          accessToken: 'ya29.old',
          created: now.subtract(const Duration(hours: 2)),
          expiresIn: const Duration(hours: 1),
          refreshToken: '1//refresh',
        ),
        oauth: GoogleOAuth(clientId: 'id', clientSecret: 's', http: http),
        onRefresh: stored.add,
      );
      final tokens = await Future.wait([
        credentials.accessToken(),
        credentials.accessToken(),
        credentials.accessToken(),
      ]);
      expect(tokens, ['ya29.new', 'ya29.new', 'ya29.new']);
      expect(fake.recorded, hasLength(1));
      expect(stored.single.refreshToken, '1//refresh');
      expect(await credentials.accessToken(), 'ya29.new');
      expect(fake.recorded, hasLength(1), reason: 'still valid');
    });

    test(
      'a store that fails keeps the old token, so the next call retries',
      () async {
        final http = HttpClientFactory();
        final fake = http.fake({
          GoogleOAuth.tokenEndpoint: Http.response({
            'access_token': 'ya29.new',
            'expires_in': 3599,
          }),
        });
        final old = GoogleToken(
          accessToken: 'ya29.old',
          created: now.subtract(const Duration(hours: 2)),
          expiresIn: const Duration(hours: 1),
          refreshToken: '1//refresh',
        );
        var storeFails = true;
        final stored = <GoogleToken>[];
        final credentials = UserCredentials(
          old,
          oauth: GoogleOAuth(clientId: 'id', clientSecret: 's', http: http),
          onRefresh: (token) {
            if (storeFails) {
              throw StateError('database down');
            }
            stored.add(token);
          },
        );
        await expectLater(credentials.accessToken(), throwsStateError);
        // Not in memory either: a token the store never saw would be served
        // by this isolate only, and silently.
        expect(credentials.token, same(old));
        storeFails = false;
        expect(await credentials.accessToken(), 'ya29.new');
        expect(fake.recorded, hasLength(2), reason: 'refreshed again');
        expect(stored.single.accessToken, 'ya29.new');
      },
    );

    test('the service account token is fetched once per isolate', () async {
      final keys = _keyPair();
      final file = File('${Directory.systemTemp.path}/daravel_google_sa.json')
        ..writeAsStringSync(
          jsonEncode({
            'type': 'service_account',
            'project_id': 'demo',
            'private_key_id': 'kid-1',
            'private_key': _pkcs8Pem(keys.privateKey),
            'client_email': 'calendar@demo.iam.gserviceaccount.com',
            'token_uri': GoogleServiceAccount.defaultTokenUri,
          }),
        );
      addTearDown(file.delete);
      final app = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'GOOGLE_APPLICATION_CREDENTIALS': file.path,
          })
          .withGoogle()
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        final fake = App.make<HttpClientFactory>().fake({
          GoogleServiceAccount.defaultTokenUri: Http.response({
            'access_token': 'ya29.service',
            'expires_in': 3599,
            'token_type': 'Bearer',
          }),
          '*': Http.response({'id': 'evt1'}),
        });
        // Each call used to build new credentials: an RSA signature and a
        // token request per API call.
        await Google.serviceCalendar().get('evt1');
        await Google.serviceCalendar().get('evt1');
        await Google.serviceCalendar(subject: 'guru@sekolah.sch.id').get('e');
        final tokenCalls = fake.recorded.where(
          (r) => r.url.toString() == GoogleServiceAccount.defaultTokenUri,
        );
        expect(tokenCalls, hasLength(2), reason: 'one per subject');
        expect(App.make<ServiceAccountCredentialsCache>().size, 2);
        expect(
          identical(
            Google.serviceCredentials(scopes: const [GoogleScopes.calendar]),
            Google.serviceCredentials(scopes: const [GoogleScopes.calendar]),
          ),
          isTrue,
        );
      });
    });

    group('a token fetch shared by requests (Review #147)', () {
      final uncaught = <Object>[];
      setUp(uncaught.clear);

      /// [call] from two request scopes at once: what each got.
      Future<List<String>> both(Future<Object?> Function() call) =>
          Future.wait([
            for (var i = 0; i < 2; i++)
              Container().runScoped('request', (_) async {
                try {
                  await call();
                  return 'value';
                } on Object catch (error) {
                  return error.runtimeType.toString();
                }
              }, onUncaughtError: (error, _) => uncaught.add(error)),
          ]).timeout(const Duration(seconds: 5));

      test(
        'a refresh that fails reaches every request waiting on it',
        () async {
          final http = HttpClientFactory();
          http.fake({
            GoogleOAuth.tokenEndpoint: Http.response({
              'access_token': 'ya29.new',
              'expires_in': 3599,
            }),
          });
          final credentials = UserCredentials(
            GoogleToken(
              accessToken: 'ya29.old',
              created: now.subtract(const Duration(hours: 2)),
              expiresIn: const Duration(hours: 1),
              refreshToken: '1//refresh',
            ),
            oauth: GoogleOAuth(clientId: 'id', clientSecret: 's', http: http),
            onRefresh: (_) async {
              await Future<void>.delayed(const Duration(milliseconds: 50));
              throw StateError('database down');
            },
          );
          expect(await both(credentials.accessToken), [
            'StateError',
            'StateError',
          ]);
          expect(uncaught, isEmpty);
        },
      );

      test('a service account fetch that fails reaches every request '
          'waiting on it', () async {
        final keys = _keyPair();
        final file =
            File('${Directory.systemTemp.path}/daravel_google_sa_fail.json')
              ..writeAsStringSync(
                jsonEncode({
                  'type': 'service_account',
                  'project_id': 'demo',
                  'private_key_id': 'kid-1',
                  'private_key': _pkcs8Pem(keys.privateKey),
                  'client_email': 'calendar@demo.iam.gserviceaccount.com',
                  'token_uri': GoogleServiceAccount.defaultTokenUri,
                }),
              );
        addTearDown(file.delete);
        final app = Application.configure(basePath: '.')
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'GOOGLE_APPLICATION_CREDENTIALS': file.path,
            })
            .withGoogle()
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        // Each singleton, made for the first time by a request.
        await app.container.runScoped<void>('request', (scope) {
          scope.put<Request>(Request.fake(path: '/first'));
          final factories = app.container.singletonFactories;
          for (final type in [
            GoogleOAuth,
            GoogleServiceAccount,
            ServiceAccountCredentialsCache,
          ]) {
            expect(factories[BindingKey(type)]!(), isNotNull);
          }
        });
        final credentials = await app.run(() {
          app.container.make<HttpClientFactory>().fake({
            GoogleServiceAccount.defaultTokenUri: Http.response({
              'error': 'internal_failure',
            }, 500),
          });
          return Google.serviceCredentials(
            scopes: const [GoogleScopes.calendar],
          );
        });
        final answers = await both(credentials.accessToken);
        expect(answers, everyElement(isNot('value')));
        expect(answers[0], answers[1], reason: 'the same error for both');
        expect(uncaught, isEmpty);
      });
    });
  });

  group('GoogleCalendar', () {
    late HttpClientFactory http;
    late HttpFake fake;
    late GoogleCalendar calendar;

    final created = {
      'id': 'evt1',
      'status': 'confirmed',
      'htmlLink': 'https://www.google.com/calendar/event?eid=evt1',
      'summary': 'Matematika XI',
      'start': {
        'dateTime': '2026-10-28T07:30:00+08:00',
        'timeZone': 'Asia/Makassar',
      },
      'end': {
        'dateTime': '2026-10-28T09:00:00+08:00',
        'timeZone': 'Asia/Makassar',
      },
      'attendees': [
        {'email': 'siswa@sekolah.sch.id', 'responseStatus': 'needsAction'},
      ],
      'hangoutLink': 'https://meet.google.com/abc-defg-hij',
      'conferenceData': {
        'createRequest': {
          'status': {'statusCode': 'success'},
        },
        'entryPoints': [
          {'entryPointType': 'phone', 'uri': 'tel:+62-21-0000'},
          {
            'entryPointType': 'video',
            'uri': 'https://meet.google.com/abc-defg-hij',
          },
        ],
      },
    };

    setUp(() {
      http = HttpClientFactory();
      fake = http.fake({
        '*/events/gone*': Http.response({
          'error': {
            'code': 410,
            'message': 'Resource has been deleted',
            'errors': [
              {'reason': 'deleted'},
            ],
          },
        }, 410),
        '*/events/missing*': Http.response({
          'error': {
            'code': 404,
            'message': 'Not Found',
            'errors': [
              {'reason': 'notFound'},
            ],
          },
        }, 404),
        '*/events?singleEvents=true*pageToken=p2*': Http.response({
          'items': [
            {'id': 'e3'},
          ],
        }),
        '*/events?singleEvents=true*': Http.response({
          'items': [
            {'id': 'e1'},
            {'id': 'e2'},
          ],
          'nextPageToken': 'p2',
        }),
        '*': Http.response(created),
      });
      calendar = GoogleCalendar(
        const GoogleCredentials.token('ya29.user'),
        calendarId: 'kelas#xi@group.calendar.google.com',
        timeZone: 'Asia/Makassar',
        http: http,
      );
    });

    test('creates an event with guests and a Meet link', () async {
      final event = await calendar.create(
        CalendarEvent(
          summary: 'Matematika XI',
          start: EventTime(DateTime(2026, 10, 28, 7, 30)),
          end: EventTime(DateTime(2026, 10, 28, 9)),
          attendees: const [
            EventAttendee('siswa@sekolah.sch.id', displayName: 'Siswa'),
          ],
          meet: true,
        ),
      );
      expect(event.id, 'evt1');
      expect(event.meetUrl, 'https://meet.google.com/abc-defg-hij');
      expect(event.conferenceStatus, 'success');
      expect(event.attendees!.single.responseStatus, 'needsAction');
      expect(event.start!.timeZone, 'Asia/Makassar');

      final request = fake.recorded.single;
      expect(request.method, 'POST');
      expect(request.header('authorization'), 'Bearer ya29.user');
      expect(
        request.url.path,
        '/calendar/v3/calendars/kelas%23xi%40group.calendar.google.com/events',
      );
      expect(request.url.queryParameters, {
        'conferenceDataVersion': '1',
        'sendUpdates': 'all',
      });
      final body = request.data();
      expect(body['start'], {
        'dateTime': '2026-10-28T07:30:00',
        'timeZone': 'Asia/Makassar',
      });
      expect(body['attendees'], [
        {'email': 'siswa@sekolah.sch.id', 'displayName': 'Siswa'},
      ]);
      final conference = (body['conferenceData']! as Map)['createRequest']!;
      expect((conference as Map)['conferenceSolutionKey'], {
        'type': 'hangoutsMeet',
      });
      expect(conference['requestId'], matches(RegExp(r'^[0-9a-f]{32}$')));
    });

    test('a UTC time is an instant; an all-day event has a date', () {
      final body = CalendarEvent(
        start: EventTime(DateTime.utc(2026, 10, 28, 1)),
        end: EventTime.date(DateTime(2026, 10, 29)),
      ).toJson('Asia/Makassar');
      expect(body, {
        'start': {'dateTime': '2026-10-28T01:00:00.000Z'},
        'end': {'date': '2026-10-29'},
      });
    });

    test('a time in a zone is an instant, in its own zone', () {
      // 09:30 in Tokyo; the calendar's zone is an hour behind.
      Clock.travelTo(DateTime.utc(2026, 10, 28, 0, 30));
      addTearDown(Clock.restore);
      final body = CalendarEvent(
        start: EventTime(Clock.nowIn('Asia/Tokyo')),
        end: EventTime(Clock.nowIn('Asia/Tokyo'), timeZone: 'Asia/Makassar'),
      ).toJson('Asia/Makassar');
      expect(body, {
        'start': {
          'dateTime': '2026-10-28T00:30:00.000Z',
          'timeZone': 'Asia/Tokyo',
        },
        'end': {
          'dateTime': '2026-10-28T00:30:00.000Z',
          'timeZone': 'Asia/Makassar',
        },
      });
    });

    test('a guest who has answered is sent back with the answer', () async {
      // Google takes the list of guests as it comes: one without a
      // responseStatus is asked again.
      final event = CalendarEvent.fromJson({
        'id': 'evt1',
        'attendees': [
          {'email': 'siswa@sekolah.sch.id', 'responseStatus': 'accepted'},
        ],
      });
      expect(
        CalendarEvent(
          attendees: [
            ...event.attendees!,
            const EventAttendee('baru@sekolah.sch.id'),
          ],
        ).toJson('UTC')['attendees'],
        [
          {'email': 'siswa@sekolah.sch.id', 'responseStatus': 'accepted'},
          {'email': 'baru@sekolah.sch.id'},
        ],
      );
    });

    test('a guest whose email Google does not say does not end the list', () {
      // events#attendees[].email: "The attendee's email address, if available."
      final event = CalendarEvent.fromJson({
        'id': 'evt1',
        'attendees': [
          {'id': '1099', 'displayName': 'Tamu', 'responseStatus': 'accepted'},
          {'email': 'siswa@sekolah.sch.id'},
        ],
      });
      expect(event.attendees!.map((guest) => guest.email), [
        '',
        'siswa@sekolah.sch.id',
      ]);
      expect(event.attendees!.first.displayName, 'Tamu');
      // Sent back as who they are, and never as nobody.
      expect(CalendarEvent(attendees: event.attendees).toJson('UTC'), {
        'attendees': [
          {'id': '1099', 'displayName': 'Tamu', 'responseStatus': 'accepted'},
          {'email': 'siswa@sekolah.sch.id'},
        ],
      });
    });

    test('patch sends only what changes', () async {
      await calendar.patch(
        'evt1',
        CalendarEvent(summary: 'Matematika XI (diundur)'),
        sendUpdates: SendUpdates.none,
      );
      final request = fake.recorded.single;
      expect(request.method, 'PATCH');
      expect(request.data(), {'summary': 'Matematika XI (diundur)'});
      expect(request.url.queryParameters['sendUpdates'], 'none');
    });

    test('patch moves a whole day to a time, and back', () async {
      // As Google does: what is sent is merged into what the event has, a null
      // takes a field away, and a date beside a dateTime is refused.
      final event = <String, Object?>{
        'id': 'evt1',
        'start': {'date': '2026-10-28'},
        'end': {'date': '2026-10-29'},
      };
      final http = HttpClientFactory()
        ..fake({
          '*': (ClientRequest request) {
            final sent = request.data();
            for (final field in ['start', 'end']) {
              final time = {
                ...event[field]! as Map<String, Object?>,
                ...sent[field]! as Map<String, Object?>,
              }..removeWhere((_, value) => value == null);
              if (time.containsKey('date') == time.containsKey('dateTime')) {
                return Http.response({
                  'error': {'code': 400, 'message': 'Invalid $field time.'},
                }, 400);
              }
              event[field] = time;
            }
            return Http.response(event);
          },
        });
      final merging = GoogleCalendar(
        const GoogleCredentials.token('tok'),
        timeZone: 'Asia/Makassar',
        http: http,
      );

      final timed = await merging.patch(
        'evt1',
        CalendarEvent(
          start: EventTime(DateTime(2026, 10, 28, 7, 30)),
          end: EventTime(DateTime(2026, 10, 28, 9)),
        ),
      );
      expect(timed.start!.allDay, isFalse);
      expect(timed.end!.allDay, isFalse);
      expect(event, {
        'id': 'evt1',
        'start': {
          'dateTime': '2026-10-28T07:30:00',
          'timeZone': 'Asia/Makassar',
        },
        'end': {'dateTime': '2026-10-28T09:00:00', 'timeZone': 'Asia/Makassar'},
      });

      final whole = await merging.patch(
        'evt1',
        CalendarEvent(
          start: EventTime.date(DateTime(2026, 10, 28)),
          end: EventTime.date(DateTime(2026, 10, 29)),
        ),
      );
      expect(whole.start!.allDay, isTrue);
      expect(whole.end!.allDay, isTrue);
      // The time zone is what the merge leaves of the time.
      expect(event, {
        'id': 'evt1',
        'start': {'date': '2026-10-28', 'timeZone': 'Asia/Makassar'},
        'end': {'date': '2026-10-29', 'timeZone': 'Asia/Makassar'},
      });
    });

    test('lists every page in order of start', () async {
      final events = await calendar.list(
        from: DateTime.utc(2026, 10, 28),
        to: DateTime.utc(2026, 10, 29),
      );
      expect([for (final e in events) e.id], ['e1', 'e2', 'e3']);
      final first = fake.recorded.first.url.queryParameters;
      expect(first['singleEvents'], 'true');
      expect(first['orderBy'], 'startTime');
      expect(first['timeMin'], '2026-10-28T00:00:00.000Z');
    });

    group('list', () {
      late HttpFake pages;

      /// A calendar of 600 events that answers with as many as it is asked
      /// for, at most 250, as Google by default.
      GoogleCalendar large({String timeZone = 'Asia/Makassar'}) {
        final http = HttpClientFactory();
        pages = http.fake({
          '*': (ClientRequest request) {
            final query = request.url.queryParameters;
            final from = int.parse(query['pageToken'] ?? '0');
            final size = min(int.parse(query['maxResults'] ?? '250'), 250);
            final to = min(from + size, 600);
            return Http.response({
              'items': [
                for (var i = from; i < to; i++) {'id': 'e$i'},
              ],
              if (to < 600) 'nextPageToken': '$to',
            });
          },
        });
        return GoogleCalendar(
          const GoogleCredentials.token('ya29.access'),
          timeZone: timeZone,
          http: http,
        );
      }

      test('has every page, and at most max when that is given', () async {
        final events = await large().list();
        expect(events, hasLength(600));
        expect(events.last.id, 'e599');
        expect(await large().list(max: 300), hasLength(300));
        expect(pages.recorded, hasLength(2));
      });

      // Two zones: one of them at least is not the system's.
      for (final (zone, from, to) in [
        (
          'Asia/Makassar',
          '2026-10-27T23:30:00.000Z',
          '2026-10-28T01:00:00.000Z',
        ),
        (
          'America/New_York',
          '2026-10-28T11:30:00.000Z',
          '2026-10-28T13:00:00.000Z',
        ),
      ]) {
        test('from and to are wall clock times in $zone', () async {
          await large(timeZone: zone).list(
            from: DateTime(2026, 10, 28, 7, 30),
            to: DateTime(2026, 10, 28, 9),
            max: 1,
          );
          final query = pages.recorded.single.url.queryParameters;
          expect(query['timeMin'], from);
          expect(query['timeMax'], to);
        });
      }

      test('from and to in UTC or in a zone are instants', () async {
        await large().list(
          from: DateTime.utc(2026, 10, 28, 7, 30),
          to: Clock.nowIn('Asia/Tokyo'),
          max: 1,
        );
        final query = pages.recorded.single.url.queryParameters;
        expect(query['timeMin'], '2026-10-28T07:30:00.000Z');
        expect(query['timeMax'], now.toIso8601String());
      });
    });

    test('a deleted event deletes fine; a missing one throws', () async {
      await calendar.delete('gone');
      await expectLater(
        calendar.get('missing'),
        throwsA(
          isA<GoogleException>()
              .having((e) => e.status, 'status', 404)
              .having((e) => e.reason, 'reason', 'notFound'),
        ),
      );
    });
  });

  test('withGoogle reads Laravel\'s and Google\'s names', () async {
    final app = Application.configure(basePath: '.')
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_TIMEZONE': 'Asia/Makassar',
          'GOOGLE_CLIENT_ID': 'id.apps.googleusercontent.com',
          'GOOGLE_CLIENT_SECRET': 'shh',
          'GOOGLE_REDIRECT_URI': 'https://app.test/google/callback',
          'GOOGLE_CALENDAR_ID': 'kelas@group.calendar.google.com',
        })
        .withGoogle()
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final fake = App.make<HttpClientFactory>().fake({
        '*': Http.response({'id': 'evt1'}),
      });
      expect(Google.config.toMap()['client_secret'], '********');
      expect(Google.oauth.redirectUri, 'https://app.test/google/callback');
      final calendar = Google.calendar(const GoogleCredentials.token('t'));
      expect(calendar.calendarId, 'kelas@group.calendar.google.com');
      expect(calendar.timeZone, 'Asia/Makassar');
      await calendar.get('evt1');
      expect(fake.recorded, hasLength(1), reason: "the application's client");
      expect(
        () => Google.serviceAccount,
        throwsA(isA<ConfigException>()),
        reason: 'no GOOGLE_APPLICATION_CREDENTIALS',
      );
    });
  });

  test('a blank Google setting counts as one that is not there', () {
    final config = GoogleConfig.fromEnv(
      Env.fromMap(const {
        'GOOGLE_REDIRECT_URI': '',
        'GOOGLE_APPLICATION_CREDENTIALS': '',
        'GOOGLE_CALENDAR_ID': ' ',
        'GOOGLE_CALENDAR_IMPERSONATE': '',
        'APP_TIMEZONE': '',
      }),
    );
    expect(config.timeZone, 'UTC');
    expect(config.redirectUri, isNull);
    expect(config.credentials, isNull);
    expect(config.calendarId, 'primary');
    expect(config.impersonate, isNull, reason: 'not `"sub": ""` in the JWT');
  });
}

void revokedTests() {
  test('credentials of one refresh token share a refresh; a failed one is '
      'tried again', () async {
    final http = HttpClientFactory();
    var fails = true;
    final fake = http.fake({
      GoogleOAuth.tokenEndpoint: (ClientRequest request) => fails
          ? Http.response({'error': 'internal_failure'}, 400)
          : Http.response({
              'access_token': 'new of ${request.data()['refresh_token']}',
              'expires_in': 3599,
              'token_type': 'Bearer',
            }),
    });
    final oauth = GoogleOAuth(clientId: 'id', clientSecret: 's', http: http);
    final stored = <String>[];
    // As Google.calendarFor makes them: anew for each request.
    Future<String> ask(String refreshToken) => UserCredentials(
      GoogleToken(
        accessToken: 'old',
        created: Clock.now().toUtc().subtract(const Duration(hours: 2)),
        expiresIn: const Duration(hours: 1),
        refreshToken: refreshToken,
      ),
      oauth: oauth,
      onRefresh: (token) => stored.add(token.accessToken),
    ).accessToken();

    final failed = await Future.wait([
      for (var i = 0; i < 2; i++)
        ask('one').then<Object>((token) => token, onError: (Object e) => e),
    ]);
    expect(failed, everyElement(isA<GoogleException>()));
    expect(fake.recorded, hasLength(1));

    fails = false;
    expect(await Future.wait([ask('one'), ask('one'), ask('two')]), [
      'new of one',
      'new of one',
      'new of two',
    ]);
    expect(fake.recorded, hasLength(3));
    expect(stored, unorderedEquals(['new of one', 'new of one', 'new of two']));
  });

  test('a revoked refresh token is not retried on every call', () async {
    final http = HttpClientFactory();
    final fake = http.fake({
      GoogleOAuth.tokenEndpoint: Http.response({
        'error': 'invalid_grant',
        'error_description': 'Token has been expired or revoked.',
      }, 400),
    });
    final credentials = UserCredentials(
      GoogleToken(
        accessToken: 'ya29.old',
        created: DateTime.utc(2026, 10, 28).subtract(const Duration(hours: 2)),
        expiresIn: const Duration(hours: 1),
        refreshToken: '1//revoked',
      ),
      oauth: GoogleOAuth(clientId: 'id', clientSecret: 's', http: http),
    );
    for (var i = 0; i < 3; i++) {
      await expectLater(
        credentials.accessToken(),
        throwsA(
          isA<GoogleException>().having(
            (e) => e.reason,
            'reason',
            'invalid_grant',
          ),
        ),
      );
    }
    expect(fake.recorded, hasLength(1), reason: 'asked Google once');
    expect(credentials.revoked, isNotNull);
    // The client remembers it too, so credentials built afresh for each
    // request (Google.calendarFor) do not ask again either.
    final oauth = credentials.oauth;
    expect(oauth.isRevoked(credentials.token), isTrue);
    await expectLater(
      UserCredentials(credentials.token, oauth: oauth).accessToken(),
      throwsA(
        isA<GoogleException>().having(
          (e) => e.reason,
          'reason',
          'invalid_grant',
        ),
      ),
    );
    expect(fake.recorded, hasLength(1), reason: 'still once');
    // After the user consented again.
    credentials.replace(
      GoogleToken(
        accessToken: 'ya29.new',
        created: Clock.now().toUtc(),
        expiresIn: const Duration(hours: 1),
        refreshToken: '1//fresh',
      ),
    );
    expect(credentials.revoked, isNull);
    expect(await credentials.accessToken(), 'ya29.new');
  });
}
