import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

/// Made by PHP's sodium (libsodium) from fixed seeds, with
/// sodium_crypto_kx_seed_keypair(str_repeat("\x01" / "\x02", 32)):
/// crypto_kx_server_session_keys, and ChaCha20-Poly1305 IETF both ways with
/// the nonce str_repeat("\x07", 12). Test keys, not secrets.
const _libsodium = (
  serverSecretKey: '9Azq+G5XdpIzMrjY/TvvhJytsZxplrwnKvH2SNlWakw=',
  serverPublicKey: 'qy/KMomDIsII+y2rUEi9Q8NVxkMPWIiXy1dJYc+pgG8=',
  clientPublicKey: '/Dszk2elIl1TqS04AyOv0DXXgXttG+R9lG9rCanL3AY=',
  serverRx: '/y45gHm9Ho68ksmO3qeSFiw6NF09jKDn2Q6iHyvZG4s=',
  serverTx: 'tB/wBb9pdJBYnvMwbtnAJQ0mKUcwWWa4qop+Q1pz3y4=',
  nonce: 'BwcHBwcHBwcHBwcH',
  // The client's request {"name":"Ana","age":17}, sealed with its tx key.
  requestEnc: '/pW9fJXcmFhWKPsC3helzNuTd/ywe0uZRnlXBN+2RbJe88AA68Iy',
  // The server's "hello", sealed with its tx key.
  responseEnc: '3gNrPi9pTZPHXECDMPruq+jjSZKs',
);

/// Made by PHP 8.3.35's sodium (libsodium 1.0.18) in the Laravel matrix
/// image, for the client key pair secret str_repeat("\x11", 16) .
/// str_repeat("\x22", 16) against the server public key above:
///   $pk = sodium_crypto_scalarmult_base($sk);
///   [$rx, $tx] = sodium_crypto_kx_client_session_keys($sk . $pk, $serverPk);
/// Test keys, not secrets.
const _libsodiumClient = (
  clientSecretKey: 'ERERERERERERERERERERESIiIiIiIiIiIiIiIiIiIiI=',
  clientPublicKey: 'k5/AU5K5jHL7HDPm8TCVBLrnBrvvD83KsljhyvTCS2Y=',
  clientRx: '+WbR5tHIpYWtQYFVHv25LeEh4oNXBpwfwvWrrYfJrAU=',
  clientTx: 'CysTemuWHA8RqslKxQHWbo7X85aYlVz45lIPxYMvUFQ=',
);

/// The client's side of crypto_kx (crypto_kx_client_session_keys): its tx
/// is the server's rx.
Future<({List<int> rx, List<int> tx})> _clientKeys(
  SimpleKeyPair client,
  List<int> serverPublicKey,
) => TeobiefyCrypto.clientSessionKeys(client, serverPublicKey);

/// The content of a zstd frame (what [TeobiefyCrypto.zstdFrame] writes),
/// read by the package's decoder; the `zstd` command line reads them too
/// (test/zstd_encoder_test.dart).
List<int> _unframe(List<int> frame) =>
    zstdDecompress(Uint8List.fromList(frame), maxOutput: 1 << 26);

/// The content of a zstd frame of raw blocks only (what
/// [TeobiefyCrypto.zstdStoredFrame] writes), read block by block.
List<int> _unframeStored(List<int> frame) {
  expect(frame.sublist(0, 4), [0x28, 0xB5, 0x2F, 0xFD]);
  expect(frame[4], 0xE0);
  final out = <int>[];
  var at = 13;
  while (true) {
    final header = frame[at] | frame[at + 1] << 8 | frame[at + 2] << 16;
    final size = header >> 3;
    expect((header >> 1) & 3, 0, reason: 'raw block');
    out.addAll(frame.sublist(at + 3, at + 3 + size));
    at += 3 + size;
    if (header & 1 == 1) {
      break;
    }
  }
  expect(at, frame.length);
  return out;
}

/// Whether [frame] has a compressed block (type 2) among its blocks.
bool _hasCompressedBlock(List<int> frame) {
  final descriptor = frame[4];
  final fcs = const [1, 2, 4, 8][descriptor >> 6];
  final single = descriptor & 0x20 != 0;
  var at = 5 + (single ? 0 : 1) + (descriptor >> 6 == 0 && !single ? 0 : fcs);
  while (at < frame.length) {
    final header = frame[at] | frame[at + 1] << 8 | frame[at + 2] << 16;
    final type = (header >> 1) & 3;
    if (type == 2) {
      return true;
    }
    at += 3 + (type == 1 ? 1 : header >> 3);
    if (header & 1 == 1) {
      break;
    }
  }
  return false;
}

void main() {
  group('libsodium', () {
    test('crypto_kx server session keys', () async {
      final server = await TeobiefyCrypto.keyPairFrom(
        base64.decode(_libsodium.serverSecretKey),
      );
      expect(
        base64.encode((await server.extractPublicKey()).bytes),
        _libsodium.serverPublicKey,
      );
      final keys = await TeobiefyCrypto.serverSessionKeys(
        server,
        base64.decode(_libsodium.clientPublicKey),
      );
      expect(base64.encode(keys.rx), _libsodium.serverRx);
      expect(base64.encode(keys.tx), _libsodium.serverTx);
    });

    test('chacha20poly1305 IETF both ways', () async {
      final nonce = base64.decode(_libsodium.nonce);
      final request = await TeobiefyCrypto.open(
        base64.decode(_libsodium.requestEnc),
        base64.decode(_libsodium.serverRx),
        nonce,
      );
      expect(utf8.decode(request), '{"name":"Ana","age":17}');
      final response = await TeobiefyCrypto.seal(
        utf8.encode('hello'),
        base64.decode(_libsodium.serverTx),
        nonce,
      );
      expect(base64.encode(response), _libsodium.responseEnc);
      await expectLater(
        TeobiefyCrypto.open(
          response,
          base64.decode(_libsodium.serverRx),
          nonce,
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });

    test('refuses a key that is not one', () async {
      final server = await TeobiefyCrypto.newKeyPair();
      await expectLater(
        TeobiefyCrypto.serverSessionKeys(server, List.filled(31, 1)),
        throwsArgumentError,
      );
      // The neutral point: an all-zero shared secret, as libsodium refuses.
      await expectLater(
        TeobiefyCrypto.serverSessionKeys(server, List.filled(32, 0)),
        throwsArgumentError,
      );
    });

    test('crypto_kx client session keys, as PHP sodium makes them', () async {
      final client = await TeobiefyCrypto.keyPairFrom(
        base64.decode(_libsodiumClient.clientSecretKey),
      );
      expect(
        base64.encode((await client.extractPublicKey()).bytes),
        _libsodiumClient.clientPublicKey,
      );
      final keys = await TeobiefyCrypto.clientSessionKeys(
        client,
        base64.decode(_libsodium.serverPublicKey),
      );
      expect(base64.encode(keys.rx), _libsodiumClient.clientRx);
      expect(base64.encode(keys.tx), _libsodiumClient.clientTx);
    });

    test("the client's keys are the server's, crossed", () async {
      for (var i = 0; i < 5; i++) {
        final client = await TeobiefyCrypto.newKeyPair();
        final server = await TeobiefyCrypto.newKeyPair();
        final ours = await TeobiefyCrypto.clientSessionKeys(
          client,
          (await server.extractPublicKey()).bytes,
        );
        final theirs = await TeobiefyCrypto.serverSessionKeys(
          server,
          (await client.extractPublicKey()).bytes,
        );
        expect(ours.tx, theirs.rx);
        expect(ours.rx, theirs.tx);
      }
    });

    test('the client refuses a key that is not one', () async {
      final client = await TeobiefyCrypto.newKeyPair();
      await expectLater(
        TeobiefyCrypto.clientSessionKeys(client, List.filled(31, 1)),
        throwsArgumentError,
      );
      await expectLater(
        TeobiefyCrypto.clientSessionKeys(client, List.filled(32, 0)),
        throwsArgumentError,
      );
    });

    test('zstdDecompress is public, with its limit', () {
      final frame = TeobiefyCrypto.zstdFrame(utf8.encode('{"a":1}'));
      expect(utf8.decode(zstdDecompress(frame, maxOutput: 64)), '{"a":1}');
      expect(
        () => zstdDecompress(frame, maxOutput: 3),
        throwsA(isA<ZstdTooLargeException>()),
      );
      expect(
        () => zstdDecompress(Uint8List.fromList([1, 2, 3, 4]), maxOutput: 64),
        throwsA(isA<ZstdFormatException>()),
      );
    });

    test('a zstd frame of raw blocks, across block boundaries', () {
      for (final size in [0, 5, 131072, 131073, 300000]) {
        final data = [for (var i = 0; i < size; i++) i % 251];
        expect(_unframeStored(TeobiefyCrypto.zstdStoredFrame(data)), data);
      }
    });

    test('zstdFrame compresses, across block boundaries', () {
      for (final size in [0, 5, 131072, 131073, 300000]) {
        final data = [for (var i = 0; i < size; i++) i % 251];
        final frame = TeobiefyCrypto.zstdFrame(data);
        expect(_unframe(frame), data);
        if (size > 1000) {
          expect(frame.length, lessThan(size ~/ 50));
          expect(_hasCompressedBlock(frame), isTrue);
        }
      }
    });
  });

  group('the middleware', () {
    late Application app;
    // How many times the /profile handler ran: a refused request must not
    // have reached it.
    var profileHits = 0;

    Future<Application> boot([
      Map<String, String> env = const {},
      bool Function(Request request)? encryptResponse,
      TeobiefyZstdEncoder? zstdEncoder,
    ]) async {
      profileHits = 0;
      final application = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 7))}',
            ...env,
          })
          .withTeobiefy(
            encryptResponse: encryptResponse,
            zstdEncoder: zstdEncoder,
          )
          .withRouting(
            apiPrefix: '/api',
            api: (router) {
              router.post('/v1/session-key', Teobiefy.handshake);
              router.group(middleware: const ['teobiefy'], (r) {
                r.post('/profile', (request) async {
                  profileHits++;
                  final input = await request.all();
                  return Teobiefy.api(200, 'ok', {
                    'echo': input['name'],
                    'seen': input.keys.toList()..sort(),
                  });
                });
                r.get('/plain', (request) => Response.text('plain'));
                // Named routes for encryptResponse (#692).
                Object? named(Request request) async =>
                    Teobiefy.api(200, 'ok', {
                      'route': request.route?.routeName,
                      'input': await request.all(),
                    });
                r.get('/posts', named).name('posts.index');
                r.post('/posts', named).name('posts.store');
                r.get('/posts/{id}', named).name('posts.show');
                r.get('/posts/{id}/comments', named).name('comments.index');
                r.post('/posts/{id}/comments', named).name('comments.store');
                r.get('/comment', named).name('comment.index');
                r.get('/admin/comments', named).name('admin.comments.index');
                r.get('/unnamed', named);
                // Sets the handshake flag as Teobiefy.handshake does.
                r
                    .get('/flagged', (request) {
                      request.attributes[Teobiefy.handshakeAttribute] = true;
                      return named(request);
                    })
                    .name('flagged.show');
                // Left out by an equal instance, as on main (review of #692).
                r
                    .post('/v1/inner-session-key', Teobiefy.handshake)
                    .withoutMiddleware(const [TeobiefyMiddleware()]);
                // The alias and an equal instance: one middleware.
                r.post('/twice', named).middleware(const [
                  TeobiefyMiddleware(),
                ]);
              });
              router.group(
                middleware: const [
                  TrimStringsMiddleware(),
                  ConvertEmptyStringsToNullMiddleware(),
                  'teobiefy',
                ],
                (r) => r.post(
                  '/trimmed',
                  (request) async =>
                      Teobiefy.api(200, 'ok', {'input': await request.all()}),
                ),
              );
            },
          )
          .create();
      await application.boot();
      addTearDown(application.shutdown);
      return application;
    }

    Future<Map<String, Object?>> json(Response response) async =>
        jsonDecode(await response.bodyText()) as Map<String, Object?>;

    Future<
      ({
        String id,
        ({List<int> rx, List<int> tx}) keys,
        Map<String, Object?> body,
      })
    >
    handshake() async {
      final client = await X25519().newKeyPair();
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/v1/session-key',
          json: {
            'client_public_key': base64.encode(
              (await client.extractPublicKey()).bytes,
            ),
          },
        ),
      );
      expect(response.status, 200);
      final body = await json(response);
      final data = body['data']! as Map<String, Object?>;
      return (
        id: data['session_id']! as String,
        keys: await _clientKeys(
          client,
          base64.decode(data['server_public_key']! as String),
        ),
        body: body,
      );
    }

    Future<Response> send(
      String sessionId,
      List<int> key,
      Map<String, Object?> payload, {
      bool tamper = false,
      String path = '/api/profile',
      String extra = 'clear',
    }) async {
      final nonce = TeobiefyCrypto.nonce();
      final sealed = await TeobiefyCrypto.seal(
        utf8.encode(jsonEncode(payload)),
        key,
        nonce,
      );
      if (tamper) {
        sealed[0] ^= 1;
      }
      return app.handle(
        Request.fake(
          method: 'POST',
          path: path,
          headers: {'X-Session-Id': sessionId},
          json: {
            'data_enc': base64.encode(sealed),
            'nonce': base64.encode(nonce),
            'extra': extra,
          },
        ),
      );
    }

    test('handshake, then an encrypted request and response', () async {
      app = await boot();
      final session = await handshake();
      expect(session.id, matches(RegExp(r'^[a-f0-9]{64}$')));
      expect(session.body['message'], 'Sesi enkripsi berhasil dibuat.');
      expect((session.body['data']! as Map)['expires_in'], 1800);
      expect(session.body['data_count'], 3, reason: "obiefy's api()");

      final response = await send(session.id, session.keys.tx, {'name': 'Ana'});
      expect(response.status, 200);
      final body = await json(response);
      expect(body.containsKey('data'), isFalse);
      expect(body['status'], 200);
      expect(body['data_count'], 2, reason: 'left as it was');
      final clear = await TeobiefyCrypto.open(
        base64.decode(body['data_enc']! as String),
        session.keys.rx,
        base64.decode(body['nonce']! as String),
      );
      // v1: base64 of the zstd frame of the JSON.
      final data = jsonDecode(
        utf8.decode(_unframe(base64.decode(utf8.decode(clear)))),
      );
      expect(data, {
        'echo': 'Ana',
        'seen': ['extra', 'name'],
      });
    });

    test(
      'TrimStrings and ConvertEmptyStringsToNull reach the clear fields, '
      'not the decrypted ones (Laravel merges the payload after them)',
      () async {
        app = await boot();
        final session = await handshake();
        final body = await json(
          await send(
            session.id,
            session.keys.tx,
            {'name': ' Ana ', 'note': ''},
            path: '/api/trimmed',
            extra: ' clear ',
          ),
        );
        expect(body['status'], 200);
        final clear = await TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
        final data = jsonDecode(
          utf8.decode(_unframe(base64.decode(utf8.decode(clear)))),
        ) as Map<String, Object?>;
        expect(data['input'], {'extra': 'clear', 'name': ' Ana ', 'note': ''});
      },
    );

    test('LIBSODIUM_PAYLOAD_V2_ENABLED seals the zstd bytes', () async {
      app = await boot({'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'});
      final session = await handshake();
      final body = await json(
        await send(session.id, session.keys.tx, {'name': 'Ana'}),
      );
      expect(body['enc_v'], 2);
      final clear = await TeobiefyCrypto.open(
        base64.decode(body['data_enc']! as String),
        session.keys.rx,
        base64.decode(body['nonce']! as String),
      );
      expect(clear.sublist(0, 4), [0x28, 0xB5, 0x2F, 0xFD]);
      expect(
        jsonDecode(utf8.decode(_unframe(clear))),
        containsPair('echo', 'Ana'),
      );
    });

    test('TEOBIEFY_ZSTD: compressed frames, or stored ones (#776)', () async {
      final name = 'Ana ' * 500;
      for (final (setting, stored) in [
        (null, false),
        ('compressed', false),
        ('stored', true),
        (' Stored ', true),
      ]) {
        app = await boot({
          'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true',
          'TEOBIEFY_ZSTD': ?setting,
        });
        expect(app.config.section<TeobiefyConfig>().zstdStored, stored);
        expect(TeobiefyConfig.check(app.env, app.config), isEmpty);
        final session = await handshake();
        final body = await json(
          await send(session.id, session.keys.tx, {'name': name}),
        );
        final clear = await TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
        final content = stored ? _unframeStored(clear) : _unframe(clear);
        expect(jsonDecode(utf8.decode(content)), containsPair('echo', name));
        expect(_hasCompressedBlock(clear), !stored, reason: '$setting');
        if (!stored) {
          expect(clear.length, lessThan(content.length ~/ 10));
        }
      }
    });

    test('an unknown TEOBIEFY_ZSTD warns and compresses (#776)', () async {
      app = await boot({'TEOBIEFY_ZSTD': 'fast'});
      expect(app.config.section<TeobiefyConfig>().zstdStored, isFalse);
      expect(
        app.config.section<TeobiefyConfig>().toMap()['zstd'],
        'compressed',
      );
      final issues = TeobiefyConfig.check(app.env, app.config).toList();
      expect(issues.map((i) => i.level), [ConfigIssueLevel.warning]);
      expect(issues.single.message, contains('TEOBIEFY_ZSTD=fast'));
    });

    test('no session: 409 SESSION_KEY_REQUIRED, never plain data', () async {
      app = await boot();
      final unknown = 'a' * 64;
      final refused = await send(unknown, List.filled(32, 1), {'name': 'x'});
      expect(refused.status, 409);
      expect(await json(refused), {
        'status': 409,
        'message': 'Sesi enkripsi tidak tersedia atau telah kedaluwarsa.',
        'data': null,
        'type': 'SESSION_KEY_REQUIRED',
      });
      // A clear body with no session is refused before the handler runs:
      // the 409 used to come after the handler had acted on the clear data.
      final response = await app.handle(
        Request.fake(method: 'POST', path: '/api/profile', json: {'a': 1}),
      );
      expect(response.status, 409);
      expect(profileHits, 0, reason: 'the handler must not see clear data');
      // Responses without data pass as they are.
      final plain = await app.handle(Request.fake(path: '/api/plain'));
      expect(await plain.bodyText(), 'plain');
    });

    test('LIBSODIUM_STRICT_PAYLOAD keeps clear data out', () async {
      app = await boot({'LIBSODIUM_STRICT_PAYLOAD': 'true'});
      final session = await handshake();
      // The clear 'extra' sent beside data_enc (see send) is dropped.
      final body = await json(
        await send(session.id, session.keys.tx, {'name': 'Ana'}),
      );
      final clear = await TeobiefyCrypto.open(
        base64.decode(body['data_enc']! as String),
        session.keys.rx,
        base64.decode(body['nonce']! as String),
      );
      final data = jsonDecode(
        utf8.decode(_unframe(base64.decode(utf8.decode(clear)))),
      );
      expect(data, {
        'echo': 'Ana',
        'seen': ['name'],
      });
      // A clear body from a client that holds a session is refused.
      final plain = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/profile',
          headers: {'X-Session-Id': session.id},
          json: {'name': 'clear'},
        ),
      );
      expect(plain.status, 406);
      expect(profileHits, 1);
    });

    test('a tampered payload is 406', () async {
      app = await boot();
      final session = await handshake();
      final response = await send(session.id, session.keys.tx, {
        'name': 'Ana',
      }, tamper: true);
      expect(response.status, 406);
      expect((await json(response))['message'], 'Invalid payload');
      expect(profileHits, 0);
    });

    test(
      'a replayed payload is 406; a forgery does not burn its nonce',
      () async {
        app = await boot();
        final session = await handshake();
        final nonce = TeobiefyCrypto.nonce();
        final sealed = await TeobiefyCrypto.seal(
          utf8.encode(jsonEncode({'name': 'Ana'})),
          session.keys.tx,
          nonce,
        );
        Future<Response> submit(List<int> body) => app.handle(
          Request.fake(
            method: 'POST',
            path: '/api/profile',
            headers: {'X-Session-Id': session.id},
            json: {
              'data_enc': base64.encode(body),
              'nonce': base64.encode(nonce),
            },
          ),
        );
        // A forged body under the same nonce fails its tag and leaves the
        // nonce unused, so the genuine request is not locked out by it.
        final forged = Uint8List.fromList(sealed)..[0] ^= 1;
        expect((await submit(forged)).status, 406);
        final first = await submit(sealed);
        expect(first.status, 200);
        expect(profileHits, 1);
        // The captured body sent again: same session, same nonce.
        final replay = await submit(sealed);
        expect(replay.status, 406);
        expect((await json(replay))['message'], 'Invalid payload');
        expect(profileHits, 1, reason: 'a replay must not reach the handler');
        // A fresh nonce from the same session still works.
        expect(
          (await send(session.id, session.keys.tx, {'name': 'B'})).status,
          200,
        );
      },
    );

    test(
      'an invalid public key is 422; sessions outlive one isolate',
      () async {
        app = await boot();
        final response = await app.handle(
          Request.fake(
            method: 'POST',
            path: '/api/v1/session-key',
            json: {'client_public_key': base64.encode(List.filled(16, 1))},
          ),
        );
        expect(response.status, 422);
        expect(
          (await json(response))['message'],
          'Client public key tidak valid.',
        );
        await app.run(() async {
          expect(
            Teobiefy.service.sessions.cache.store.scope,
            isNot(StateScope.isolate),
            reason: 'the default memory store is per isolate',
          );
        });
      },
    );

    test('the legacy key only when enabled, with a warning', () async {
      final legacy = base64.encode(List.filled(32, 9));
      app = await boot({
        'LIBSODIUM_LEGACY_KEY_ENABLED': 'true',
        'LIBSODIUM_LEGACY_KEY': legacy,
      });
      final response = await send('', base64.decode(legacy), {'name': 'Old'});
      expect(response.status, 200);
      final issues = TeobiefyConfig.check(
        app.env,
        app.config,
      ).map((i) => i.level);
      expect(issues, [ConfigIssueLevel.warning]);
      // A client that presents a session id the store does not know
      // (expired, another server) is told to handshake again, not given
      // the 406 the legacy key would produce for its body.
      final expired = await send('b' * 64, base64.decode(legacy), {
        'name': 'Old',
      });
      expect(expired.status, 409);
      expect((await json(expired))['type'], 'SESSION_KEY_REQUIRED');
      expect(profileHits, 1);
    });

    group('zstdEncoder (#776)', () {
      // What the client opens: the sealed bytes, which with
      // LIBSODIUM_PAYLOAD_V2_ENABLED are the frame itself.
      Future<Uint8List> sealedFrame(
        List<int> Function(Uint8List data)? encoder,
      ) async {
        app = await boot(
          {'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'},
          null,
          encoder == null ? null : (data) => Uint8List.fromList(encoder(data)),
        );
        final session = await handshake();
        final body = await json(
          await send(session.id, session.keys.tx, {'name': 'Ana'}),
        );
        expect(body['status'], 200);
        return TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
      }

      // The JSON of `data` the /profile handler answers with.
      final answer = utf8.encode(
        jsonEncode({
          'echo': 'Ana',
          'seen': ['extra', 'name'],
        }),
      );

      test(
        'the encoder frames data and its bytes are sealed unchanged',
        () async {
          final seen = <List<int>>[];
          // A frame no stored-block writer makes: the content is a marker.
          final marker = TeobiefyCrypto.zstdFrame(utf8.encode('"marker"'));
          final clear = await sealedFrame((data) {
            seen.add(data);
            return marker;
          });
          expect(seen, [answer], reason: 'the JSON of data, once');
          expect(clear, marker);
          expect(
            utf8.decode(zstdDecompress(clear, maxOutput: 1024)),
            '"marker"',
          );
        },
      );

      test('v1 seals the base64 of the encoder\'s frame', () async {
        final marker = TeobiefyCrypto.zstdFrame(utf8.encode('"marker"'));
        app = await boot({}, null, (_) => marker);
        final session = await handshake();
        final body = await json(
          await send(session.id, session.keys.tx, {'name': 'Ana'}),
        );
        final clear = await TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
        expect(base64.decode(utf8.decode(clear)), marker);
      });

      test('an asynchronous encoder is awaited', () async {
        final marker = TeobiefyCrypto.zstdFrame(utf8.encode('"later"'));
        app = await boot(
          {'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'},
          null,
          (_) async => marker,
        );
        final session = await handshake();
        final body = await json(
          await send(session.id, session.keys.tx, {'name': 'Ana'}),
        );
        final clear = await TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
        expect(clear, marker);
      });

      test('the default is TeobiefyCrypto.zstdFrame, byte for byte', () async {
        expect(await sealedFrame(null), TeobiefyCrypto.zstdFrame(answer));
        expect(
          app.container.make<TeobiefyService>().zstdEncoder,
          same(TeobiefyCrypto.zstdFrame),
        );
      });

      for (final (kind, encoder, says)
          in <(String, TeobiefyZstdEncoder, String)>[
            (
              'throws',
              (_) => throw StateError('libzstd is not loaded'),
              'failed (StateError)',
            ),
            (
              'fails asynchronously',
              (_) async => throw StateError('no libzstd'),
              'failed (StateError)',
            ),
            // Output without the frame's magic number: not sealed as it is.
            ('returns raw JSON', (data) => data, 'not a zstd frame'),
            ('returns no bytes', (_) => Uint8List(0), 'not a zstd frame'),
            (
              'returns three bytes of the magic',
              (_) => Uint8List.fromList(const [0x28, 0xB5, 0x2F]),
              'not a zstd frame',
            ),
          ]) {
        test('an encoder that $kind falls back, with one warning', () async {
          app = await boot(
            {'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'},
            null,
            encoder,
          );
          final spy = await app.run(() async => Log.spy());
          final session = await handshake();
          for (var i = 0; i < 2; i++) {
            final response = await send(session.id, session.keys.tx, {
              'name': 'Ana',
            });
            expect(response.status, 200);
            final body = await json(response);
            final clear = await TeobiefyCrypto.open(
              base64.decode(body['data_enc']! as String),
              session.keys.rx,
              base64.decode(body['nonce']! as String),
            );
            expect(clear, TeobiefyCrypto.zstdFrame(answer));
          }
          expect(spy.matching(LogLevel.warning, 'zstd encoder'), hasLength(1));
          expect(
            spy.matching(LogLevel.warning, 'zstd encoder').single.message,
            allOf(contains(says), isNot(contains('libzstd'))),
            reason: 'the type of the exception, not its message',
          );
        });
      }

      group('with TEOBIEFY_ZSTD', () {
        Future<Uint8List> opened(
          Map<String, String> env, [
          TeobiefyZstdEncoder? encoder,
        ]) async {
          app = await boot(
            {'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true', ...env},
            null,
            encoder,
          );
          final session = await handshake();
          final body = await json(
            await send(session.id, session.keys.tx, {'name': 'Ana'}),
          );
          expect(body['status'], 200);
          return TeobiefyCrypto.open(
            base64.decode(body['data_enc']! as String),
            session.keys.rx,
            base64.decode(body['nonce']! as String),
          );
        }

        test('an encoder of the application wins over stored', () async {
          final marker = TeobiefyCrypto.zstdFrame(utf8.encode('"marker"'));
          Uint8List encoder(Uint8List data) => marker;
          expect(
            await opened(const {'TEOBIEFY_ZSTD': 'stored'}, encoder),
            marker,
          );
          expect(
            app.container.make<TeobiefyService>().zstdEncoder,
            same(encoder),
          );
        });

        test('without one, stored selects zstdStoredFrame', () async {
          expect(
            await opened(const {'TEOBIEFY_ZSTD': 'stored'}),
            TeobiefyCrypto.zstdStoredFrame(answer),
          );
          expect(
            app.container.make<TeobiefyService>().zstdEncoder,
            same(TeobiefyCrypto.zstdStoredFrame),
          );
          expect(await opened(const {}), TeobiefyCrypto.zstdFrame(answer));
        });

        for (final (setting, builtIn) in [
          ('stored', TeobiefyCrypto.zstdStoredFrame),
          ('compressed', TeobiefyCrypto.zstdFrame),
        ]) {
          test('a failing encoder falls back to the $setting writer', () async {
            final clear = await opened({
              'TEOBIEFY_ZSTD': setting,
            }, (_) => throw StateError('libzstd is not loaded'));
            expect(clear, builtIn(answer));
          });
        }
      });

      test('an encoder that overwrites its input and throws: the fallback '
          'frames the JSON intact', () async {
        app = await boot({'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'}, null, (
          data,
        ) {
          data.fillRange(0, data.length, 0x20);
          throw StateError('libzstd crashed');
        });
        final spy = await app.run(() async => Log.spy());
        final session = await handshake();
        final body = await json(
          await send(session.id, session.keys.tx, {'name': 'Ana'}),
        );
        final clear = await TeobiefyCrypto.open(
          base64.decode(body['data_enc']! as String),
          session.keys.rx,
          base64.decode(body['nonce']! as String),
        );
        expect(clear, TeobiefyCrypto.zstdFrame(answer));
        // The write itself throws, before the encoder's own error.
        expect(
          spy.matching(LogLevel.warning, 'zstd encoder').single.message,
          contains('failed (UnsupportedError)'),
        );
      });

      test('the warning is per application', () async {
        TeobiefyZstdEncoder broken() =>
            (_) => throw StateError('broken');
        for (var i = 0; i < 2; i++) {
          app = await boot({}, null, broken());
          final spy = await app.run(() async => Log.spy());
          final session = await handshake();
          await send(session.id, session.keys.tx, {'name': 'Ana'});
          expect(spy.matching(LogLevel.warning, 'zstd encoder'), hasLength(1));
        }
      });
    });

    group('encryptResponse (#692)', () {
      // The Laravel application's allowlist: these answer encrypted.
      bool allowlist(Request request) =>
          Teobiefy.routeIs(request, const ['posts.show', 'comments.*']);

      Future<Response> get(String path, [String? sessionId]) => app.handle(
        Request.fake(path: path, headers: {'X-Session-Id': ?sessionId}),
      );

      Future<Object?> opened(Map<String, Object?> body, List<int> rx) async =>
          jsonDecode(
            utf8.decode(
              _unframe(
                base64.decode(
                  utf8.decode(
                    await TeobiefyCrypto.open(
                      base64.decode(body['data_enc']! as String),
                      rx,
                      base64.decode(body['nonce']! as String),
                    ),
                  ),
                ),
              ),
            ),
          );

      test(
        'allowlisted routes answer encrypted, the others in clear',
        () async {
          app = await boot(const {}, allowlist);
          final session = await handshake();
          final shown = await json(await get('/api/posts/7', session.id));
          expect(shown.containsKey('data'), isFalse);
          expect(await opened(shown, session.keys.rx), {
            'route': 'posts.show',
            'input': <String, Object?>{},
          });
          final listed = await get('/api/posts', session.id);
          expect(listed.status, 200);
          expect(await json(listed), {
            'status': 200,
            'message': 'ok',
            'data': {'route': 'posts.index', 'input': <String, Object?>{}},
            'data_count': 2,
          });
        },
      );

      test('a wildcard matches as Str::is, anchored at both ends', () async {
        app = await boot(const {}, allowlist);
        final session = await handshake();
        // A slash at the end or an escape reaches the same route, and its
        // name decides, not the path as sent.
        for (final path in [
          '/api/posts/7/comments',
          '/api/posts/7/',
          '/api/posts/%37',
        ]) {
          final body = await json(await get(path, session.id));
          expect(body.keys, contains('data_enc'), reason: path);
          expect(
            await opened(body, session.keys.rx),
            containsPair(
              'route',
              path.endsWith('comments') ? 'comments.index' : 'posts.show',
            ),
            reason: path,
          );
        }
        final stored = await json(
          await send(session.id, session.keys.tx, {
            'name': 'Ana',
          }, path: '/api/posts/7/comments'),
        );
        expect(
          await opened(stored, session.keys.rx),
          containsPair('route', 'comments.store'),
        );
        for (final (path, name) in [
          ('/api/comment', 'comment.index'),
          ('/api/admin/comments', 'admin.comments.index'),
          ('/api/unnamed', null),
        ]) {
          final body = await json(await get(path, session.id));
          expect(body['data'], containsPair('route', name), reason: path);
          expect(body.containsKey('data_enc'), isFalse, reason: path);
        }
      });

      test(
        'Teobiefy.routeIs: the route name against Str::is patterns',
        () async {
          app = await boot();
          final routes = await app.run(() => App.make<Router>());
          expect(routes, isNotNull);
          bool on(String path, List<String> patterns) {
            final request = Request.fake(path: path);
            final route = (routes.routes.firstWhere((r) => r.path == path));
            request.bindRoute(route, const {});
            return Teobiefy.routeIs(request, patterns);
          }

          // No route bound, and a route without a name: false, as Laravel's
          // routeIs().
          expect(
            Teobiefy.routeIs(Request.fake(path: '/x'), const ['*']),
            isFalse,
          );
          expect(on('/api/unnamed', const ['*']), isFalse);
          // The template a route's name stands for, whatever path was sent.
          expect(
            routes.routes.where((r) => r.routeName == 'posts.show').single.path,
            '/api/posts/{id}',
          );
          expect(on('/api/posts', const ['*']), isTrue);
          expect(on('/api/posts', const ['posts.index']), isTrue);
          expect(on('/api/posts', const ['posts.show', 'posts.*']), isTrue);
          expect(on('/api/posts', const ['posts.show']), isFalse);
          expect(on('/api/posts', const ['Posts.index']), isFalse);
          expect(on('/api/posts', const ['*.index']), isTrue);
          expect(on('/api/posts', const ['posts']), isFalse);
          expect(on('/api/posts', const []), isFalse);
          expect(on('/api/admin/comments', const ['comments.*']), isFalse);
          expect(on('/api/admin/comments', const ['*comments.*']), isTrue);
        },
      );

      test('a request is decrypted on a route that answers in clear', () async {
        app = await boot(const {}, allowlist);
        final session = await handshake();
        final response = await send(session.id, session.keys.tx, {
          'name': 'Ana',
        }, path: '/api/posts');
        expect(response.status, 200);
        expect(await json(response), {
          'status': 200,
          'message': 'ok',
          'data': {
            'route': 'posts.store',
            'input': {'name': 'Ana', 'extra': 'clear'},
          },
          'data_count': 2,
        });
        // The checks of the request side stay: a tampered body is 406, an
        // encrypted body without a session 409, a clear body without one
        // 409 before the handler.
        expect(
          (await send(
            session.id,
            session.keys.tx,
            {'name': 'Ana'},
            path: '/api/posts',
            tamper: true,
          )).status,
          406,
        );
        expect(
          (await send('c' * 64, session.keys.tx, {
            'name': 'Ana',
          }, path: '/api/posts')).status,
          409,
        );
        expect(
          (await app.handle(
            Request.fake(method: 'POST', path: '/api/posts', json: {'a': 1}),
          )).status,
          409,
        );
        // Without a session and without a body, a clear route answers.
        final open = await get('/api/posts');
        expect(open.status, 200);
        expect(
          (await json(open))['data'],
          containsPair('route', 'posts.index'),
        );
        // An encrypted route still asks for the session.
        final closed = await get('/api/posts/7');
        expect(closed.status, 409);
        expect((await json(closed))['type'], 'SESSION_KEY_REQUIRED');
      });

      test('a denylist keeps new and unnamed routes encrypted', () async {
        app = await boot(
          const {},
          (request) => !Teobiefy.routeIs(request, const ['posts.index']),
        );
        final session = await handshake();
        expect(
          (await json(await get('/api/posts', session.id)))['data'],
          containsPair('route', 'posts.index'),
        );
        for (final path in ['/api/unnamed', '/api/comment', '/api/posts/7']) {
          final body = await json(await get(path, session.id));
          expect(body.keys, contains('data_enc'), reason: path);
        }
      });

      test('the handshake still answers in clear, whatever the predicate '
          'says', () async {
        var asked = 0;
        app = await boot(const {}, (request) {
          asked++;
          return true;
        });
        final session = await handshake();
        expect(session.body['data'], contains('session_id'));
        // The flag still means "the client has no key yet": it wins over
        // a predicate that encrypts everything.
        final flagged = await get('/api/flagged');
        expect(flagged.status, 200);
        expect(
          (await json(flagged))['data'],
          containsPair('route', 'flagged.show'),
        );
        expect(asked, 0, reason: 'the flag is read before the predicate');
        // The session from the handshake works.
        final body = await json(
          await send(session.id, session.keys.tx, {'name': 'Ana'}),
        );
        expect(body.keys, contains('data_enc'));
        expect(asked, 1);
      });

      test('a predicate that throws sends no clear data', () async {
        app = await boot(const {
          'APP_DEBUG': 'false',
        }, (request) => throw StateError('no decision'));
        final session = await handshake();
        final response = await get('/api/posts/7', session.id);
        expect(response.status, 500);
        expect(await response.bodyText(), isNot(contains('posts.show')));
      });

      test('withoutMiddleware(const [TeobiefyMiddleware()]) leaves out the '
          'alias, so a handshake inside the group answers', () async {
        app = await boot();
        final client = await X25519().newKeyPair();
        final response = await app.handle(
          Request.fake(
            method: 'POST',
            path: '/api/v1/inner-session-key',
            json: {
              'client_public_key': base64.encode(
                (await client.extractPublicKey()).bytes,
              ),
            },
          ),
        );
        expect(response.status, 200);
        expect((await json(response))['data'], contains('session_id'));
      });

      test('the alias and const TeobiefyMiddleware() run once', () async {
        // Strict, a second run would see the merged input as a clear body
        // from a client with a session and answer 406.
        app = await boot(const {'LIBSODIUM_STRICT_PAYLOAD': 'true'});
        final session = await handshake();
        final response = await send(session.id, session.keys.tx, {
          'name': 'Ana',
        }, path: '/api/twice');
        expect(response.status, 200);
        expect(await opened(await json(response), session.keys.rx), {
          'route': null,
          'input': {'name': 'Ana'},
        });
      });

      test('equal when encryptResponse is the same function', () {
        bool other(Request request) => true;
        expect(
          const TeobiefyMiddleware(),
          TeobiefyMiddleware(encryptResponse: null),
        );
        expect(
          TeobiefyMiddleware(encryptResponse: allowlist),
          TeobiefyMiddleware(encryptResponse: allowlist),
        );
        expect(
          TeobiefyMiddleware(encryptResponse: allowlist).hashCode,
          TeobiefyMiddleware(encryptResponse: allowlist).hashCode,
        );
        expect(
          TeobiefyMiddleware(encryptResponse: allowlist),
          isNot(TeobiefyMiddleware(encryptResponse: other)),
        );
        expect(
          TeobiefyMiddleware(encryptResponse: allowlist),
          isNot(const TeobiefyMiddleware()),
        );
      });

      test('as global middleware: the route is known after the handler; '
          'a fallback without a name counts as unnamed', () async {
        for (final denylist in [false, true]) {
          final application = Application.configure(basePath: '.')
              .withEnv({
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 7))}',
              })
              .withTeobiefy()
              .withMiddleware(
                (middleware) => middleware.use([
                  TeobiefyMiddleware(
                    encryptResponse: denylist
                        ? (request) =>
                              !Teobiefy.routeIs(request, const ['posts.index'])
                        : allowlist,
                  ),
                ]),
              )
              .withRouting(
                apiPrefix: '/api',
                api: (router) {
                  Object? named(Request request) => Teobiefy.api(200, 'ok', {
                    'route': request.route?.routeName,
                  });
                  router.get('/posts', named).name('posts.index');
                  router.get('/posts/{id}', named).name('posts.show');
                  router.fallback(named);
                },
              )
              .create();
          await application.boot();
          addTearDown(application.shutdown);
          // A global teobiefy refuses the handshake's clear body; the
          // session is made by hand.
          final client = await X25519().newKeyPair();
          final made = await application.run(
            () async => Teobiefy.service.sessions.establish(
              base64.encode((await client.extractPublicKey()).bytes),
            ),
          );
          final keys = await _clientKeys(
            client,
            base64.decode(made.serverPublicKey),
          );
          Future<Map<String, Object?>> fetch(String path) async => jsonDecode(
            await (await application.handle(
              Request.fake(
                path: path,
                headers: {'X-Session-Id': made.sessionId},
              ),
            )).bodyText(),
          ) as Map<String, Object?>;

          final index = await fetch('/api/posts');
          expect(index['data'], {'route': 'posts.index'}, reason: '$denylist');
          final show = await fetch('/api/posts/7');
          expect(show.containsKey('data'), isFalse, reason: '$denylist');
          expect(await opened(show, keys.rx), {'route': 'posts.show'});
          final fallback = await fetch('/api/nowhere');
          if (denylist) {
            expect(fallback.containsKey('data'), isFalse);
            expect(await opened(fallback, keys.rx), {'route': null});
          } else {
            expect(fallback['data'], {'route': null});
          }
        }
      });

      test('the default is unchanged: every route answers encrypted', () async {
        expect(const TeobiefyMiddleware().encryptResponse, isNull);
        app = await boot();
        // The alias is the instance it was before encryptResponse existed.
        final alias = await app.run(
          () => App.make<MiddlewareRegistry>().expand('teobiefy').single,
        );
        expect(identical(alias.middleware, const TeobiefyMiddleware()), isTrue);
        final session = await handshake();
        for (final path in [
          '/api/posts',
          '/api/posts/7',
          '/api/comment',
          '/api/unnamed',
        ]) {
          final body = await json(await get(path, session.id));
          expect(body.containsKey('data'), isFalse, reason: path);
          expect(body.keys, contains('data_enc'), reason: path);
        }
        // And without a session, a response with data is 409.
        expect((await get('/api/posts')).status, 409);
      });
    });
  });

  test('api() leaves data_count out on request (v0.3)', () async {
    Future<Map<String, Object?>> body(
      Object? data, {
      required bool count,
    }) async {
      final response = Teobiefy.api(200, 'ok', data, includeDataCount: count);
      return jsonDecode(await response.bodyText()) as Map<String, Object?>;
    }

    expect(await body([1, 2], count: true), containsPair('data_count', 2));
    expect(await body({'a': 1}, count: true), containsPair('data_count', 1));
    expect((await body([1, 2], count: false)).keys, [
      'status',
      'message',
      'data',
    ]);
  });

  test('no key file or secret in the package', () {
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is File) {
        expect(file.readAsStringSync(), isNot(contains('PRIVATE KEY')));
      }
    }
    expect(Uint8List(0), isEmpty);
  });
}
