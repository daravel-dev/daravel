import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Made by PHP 8.3's sodium and OpenSSL, as `PayloadCipher` and
/// `PayloadSigner` call them: key 0x11 repeated, signing key 0x22 repeated,
/// payload `{"name":"Ana","age":17}`. Test keys, not secrets.
const _php = (
  key: 'ERERERERERERERERERERERERERERERERERERERERERE=',
  signingKey: 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=',
  xchacha: 'wYYZ6BUOIQ2g1UbF7MHct+wiXsR9hAlcA9svBQcrOvoSzbbQWWi4',
  xnonce: 'MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz',
  chacha: 'OATzkWG4obJnW2jan/pdTenJc2koB5whgfsz15FcoCeMd/GCjArV',
  cnonce: 'RERERERERERERERE',
  gcm: 'VNilC6XZOvAqxrERdIkq/zN8NpaCnQtyxLf1rlPpVEHceIx2PxVi',
  gnonce: 'VVVVVVVVVVVVVVVV',
  hmac: '3GmBivFjTAhfjGbtEuz9hLS7tAKp2S9iHmRgG8x58BI=',
);

const String _payload = '{"name":"Ana","age":17}';

TeobiefyProfiles _profiles({
  String cipher = 'xchacha20-poly1305',
  bool replay = false,
  CacheRepository? store,
  int minCompress = 1024,
  int maxBytes = 10485760,
  Map<String, String> keys = const {},
  String? activeKid,
  TeobiefyZstdEncoder? zstdEncoder,
  bool zstdStored = false,
}) => TeobiefyProfiles(
  TeobiefyProfilesConfig(
    cipher: cipher,
    replayProtection: replay,
    minCompressBytes: minCompress,
    maxDecompressedBytes: maxBytes,
    zstdStored: zstdStored,
  ),
  encryption: TeobiefyKeyRing(
    keys: keys,
    activeKid: activeKid,
    legacyKey: _php.key,
  ),
  signing: TeobiefyKeyRing(legacyKey: _php.signingKey),
  replayStore: store,
  zstdEncoder: zstdEncoder,
);

void main() {
  group('reads what PHP wrote', () {
    for (final (cipher, data, nonce) in [
      ('xchacha20-poly1305', _php.xchacha, _php.xnonce),
      ('chacha20-poly1305-ietf', _php.chacha, _php.cnonce),
      ('aes-256-gcm', _php.gcm, _php.gnonce),
    ]) {
      test(cipher, () async {
        final decoded = await _profiles(cipher: cipher).decodeRequest({
          'data_enc': data,
          'nonce': nonce,
          'cipher': cipher,
        }, TeobiefyProfile.encrypted);
        expect(decoded, {'name': 'Ana', 'age': 17});
      });
    }

    test('hmac-sha256, the signed bytes being the payload', () async {
      final decoded = await _profiles().decodeRequest({
        'data_comp': base64.encode(utf8.encode(_payload)),
        'sig': _php.hmac,
        'sig_alg': 'hmac-sha256',
      }, TeobiefyProfile.signed);
      expect(decoded, {'name': 'Ana', 'age': 17});
    });
  });

  group('writes what PHP reads', () {
    test('the same bytes as sodium and OpenSSL', () async {
      for (final (cipher, data, nonce) in [
        ('xchacha20-poly1305', _php.xchacha, _php.xnonce),
        ('chacha20-poly1305-ietf', _php.chacha, _php.cnonce),
        ('aes-256-gcm', _php.gcm, _php.gnonce),
      ]) {
        final sealed = await _profiles(cipher: cipher).encrypt(
          utf8.encode(_payload),
          base64.decode(nonce),
          base64.decode(_php.key),
        );
        expect(base64.encode(sealed), data, reason: cipher);
      }
    });

    test('the signed envelope keeps the rest of the response', () async {
      final envelope = await _profiles().transformResponse({
        'status': 200,
        'message': 'ok',
        'data': {'a': 1},
        'data_count': 1,
      }, TeobiefyProfile.signed);
      expect(envelope.keys, [
        'status',
        'message',
        'data_count',
        'data_comp',
        'compression',
        'sig',
        'sig_alg',
      ]);
      expect(envelope['compression'], 'none');
    });

    test('a key of 32 letters and digits is raw text, although it could be '
        'base64 of 24 bytes', () async {
      final text = 'k3y' * 10 + 'ab';
      for (final (given, expected) in [
        (text, utf8.encode(text)),
        (_php.key, base64.decode(_php.key)),
        ('base64:${_php.key}', base64.decode(_php.key)),
        // Long enough either way: base64, as before.
        ('ab' * 32, base64.decode('ab' * 32)),
        // Said to be base64.
        ('base64:$text', base64.decode(text)),
      ]) {
        expect(
          TeobiefyKeyRing(legacyKey: given).active().$2,
          expected,
          reason: given,
        );
      }
    });

    test('kid only with a named key', () async {
      final named = await _profiles(
        keys: {'v2': _php.key},
        activeKid: 'v2',
      ).transformResponse({'data': 1}, TeobiefyProfile.encrypted);
      expect(named['kid'], 'v2');
      final legacy = await _profiles().transformResponse({
        'data': 1,
      }, TeobiefyProfile.encrypted);
      expect(legacy.containsKey('kid'), isFalse);
    });

    test(
      'zstd frames are compressed, or stored with TEOBIEFY_ZSTD (#776)',
      () async {
        final data = [
          for (var i = 0; i < 100; i++)
            {'id': i, 'name': 'Ana', 'kelas': 'XII'},
        ];
        final clear = utf8.encode(jsonEncode(data));
        for (final stored in [false, true]) {
          final response = await _profiles(zstdStored: stored)
              .transformResponse({'data': data}, TeobiefyProfile.compressed);
          final frame = base64.decode(response['data_comp']! as String);
          expect(zstdDecompress(frame, maxOutput: 1 << 20), clear);
          if (stored) {
            // One raw block: the header, then the JSON as it is.
            expect(frame.length, clear.length + 16);
          } else {
            expect(frame.length, lessThan(clear.length ~/ 10));
          }
        }
      },
    );

    test('TEOBIEFY_ZSTD in the profiles settings (#776)', () {
      for (final (value, stored) in [
        (null, false),
        ('compressed', false),
        ('STORED', true),
        ('other', false),
      ]) {
        final config = TeobiefyProfilesConfig.fromEnv(
          Env.fromMap({'TEOBIEFY_ZSTD': ?value}),
        );
        expect(config.zstdStored, stored, reason: '$value');
        expect(config.toMap()['zstd'], stored ? 'stored' : 'compressed');
      }
    });

    test('compression waits for min_bytes', () async {
      final small = await _profiles().transformResponse({
        'data': 'x',
      }, TeobiefyProfile.compressed);
      expect(small['compression'], 'none');
      final large = await _profiles(minCompress: 1)
          .transformResponse({'data': 'x'}, TeobiefyProfile.compressed);
      expect(large['compression'], 'zstd');
      expect(base64.decode(large['data_comp']! as String).sublist(0, 4), [
        0x28,
        0xB5,
        0x2F,
        0xFD,
      ]);
    });
  });

  group('round trips', () {
    for (final profile in TeobiefyProfile.values) {
      test(profile.label, () async {
        if (profile == TeobiefyProfile.plain) {
          return;
        }
        final profiles = _profiles(minCompress: 1);
        final sealed = await profiles.transformResponse({
          'data': {'name': 'Ana é'},
        }, profile);
        expect(sealed.containsKey('data'), isFalse);
        expect(await profiles.decodeRequest(sealed, profile), {
          'name': 'Ana é',
        });
      });
    }
  });

  group('refuses', () {
    Future<Map<String, Object?>> sealed([TeobiefyProfiles? p]) =>
        (p ?? _profiles()).transformResponse({
          'data': {'a': 1},
        }, TeobiefyProfile.encrypted);

    test('a tampered ciphertext', () async {
      final body = await sealed();
      final bytes = base64.decode(body['data_enc']! as String);
      bytes[0] ^= 1;
      expect(
        _profiles().decodeRequest({
          ...body,
          'data_enc': base64.encode(bytes),
        }, TeobiefyProfile.encrypted),
        throwsA(isA<TeobiefyInvalidPayload>()),
      );
    });

    test('another cipher, a missing field, an unknown key id', () async {
      final body = await sealed();
      for (final broken in [
        {...body, 'cipher': 'aes-256-gcm'},
        {...body}..remove('nonce'),
        {...body, 'kid': 'nope'},
        {...body, 'data_enc': 'not base64!'},
      ]) {
        expect(
          _profiles().decodeRequest(broken, TeobiefyProfile.encrypted),
          throwsA(isA<TeobiefyInvalidPayload>()),
          reason: '$broken',
        );
      }
    });

    test('the limit after decompression counts the payload, not the replay '
        'envelope around it: what a server writes, the same settings '
        'read', () async {
      for (final profile in [
        TeobiefyProfile.compressedEncrypted,
        TeobiefyProfile.compressedSigned,
      ]) {
        final profiles = _profiles(
          replay: true,
          store: CacheRepository(MemoryStore()),
          maxBytes: 10000,
        );
        // {"s":"…"} of [bytes] in all; base64 makes a third more of it.
        Future<Map<String, Object?>> roundTrip(int bytes) async =>
            profiles.decodeRequest(
              await profiles.transformResponse({
                'data': {'s': 'a' * (bytes - 8)},
              }, profile),
              profile,
            );
        expect((await roundTrip(10000))['s'], hasLength(9992));
        await expectLater(
          roundTrip(10001),
          throwsA(isA<TeobiefyPayloadTooLarge>()),
        );
      }
    });

    test('a payload over the limit is that again when it comes again: it '
        'is refused before its nonce is taken', () async {
      final profiles = _profiles(
        replay: true,
        store: CacheRepository(MemoryStore()),
        maxBytes: 10000,
      );
      const profile = TeobiefyProfile.compressedEncrypted;
      final body = await profiles.transformResponse({
        'data': {'s': 'a' * 10000},
      }, profile);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          profiles.decodeRequest(body, profile),
          throwsA(isA<TeobiefyPayloadTooLarge>()),
        );
      }
    });

    test('a bad signature or another algorithm', () async {
      final body = {
        'data_comp': base64.encode(utf8.encode(_payload)),
        'sig': base64.encode(List.filled(32, 7)),
      };
      expect(
        _profiles().decodeRequest(body, TeobiefyProfile.signed),
        throwsA(isA<TeobiefyInvalidSignature>()),
      );
      expect(
        _profiles().decodeRequest({
          ...body,
          'sig': _php.hmac,
          'sig_alg': 'none',
        }, TeobiefyProfile.signed),
        throwsA(isA<TeobiefyInvalidSignature>()),
      );
    });

    test('a frame with compressed blocks, and a zip bomb', () async {
      // A real frame of PHP's zstd_compress().
      final compressed = File('test/fixtures/zstd/small.zst').readAsBytesSync();
      expect(
        await _profiles().decodeRequest({
          'data_comp': base64.encode(compressed),
          'compression': 'zstd',
        }, TeobiefyProfile.compressed),
        containsPair('status', 'ok'),
      );
      // One RLE block of 1000 bytes.
      final header = 1 | (1 << 1) | (1000 << 3);
      final bomb = Uint8List.fromList([
        0x28, 0xB5, 0x2F, 0xFD, 0x20, 0, //
        header & 0xFF, (header >> 8) & 0xFF, (header >> 16) & 0xFF, 0x41,
      ]);
      expect(
        _profiles(maxBytes: 100).decodeRequest({
          'data_comp': base64.encode(bomb),
          'compression': 'zstd',
        }, TeobiefyProfile.compressed),
        throwsA(isA<TeobiefyPayloadTooLarge>()),
      );
    });
  });

  test('an oversized field is refused before it is decoded', () {
    final profiles = _profiles(maxBytes: 100);
    // Not base64, so reaching the decoder would answer otherwise.
    expect(
      profiles.decodeRequest({
        'data_comp': '!' * 10000,
        'compression': 'zstd',
      }, TeobiefyProfile.compressed),
      throwsA(isA<TeobiefyPayloadTooLarge>()),
    );
  });

  test('a field within the limit reaches the decoder', () {
    expect(
      _profiles(maxBytes: 100).decodeRequest({
        'data_comp': '!' * 100,
        'compression': 'zstd',
      }, TeobiefyProfile.compressed),
      throwsA(isA<TeobiefyInvalidPayload>()),
    );
  });

  test('an unknown TEOBIEFY_ZSTD warns once, with or without withTeobiefy '
      '(#776)', () async {
    for (final both in [false, true]) {
      final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      var builder = Application.configure(basePath: base.path).withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
        'TEOBIEFY_ZSTD': 'fast',
      });
      if (both) {
        builder = builder.withTeobiefy();
      }
      final app = builder.withTeobiefyProfiles().create();
      await app.boot();
      try {
        final warnings = [
          for (final check in app.configChecks)
            for (final issue in check(app.env, app.config))
              if (issue.message.contains('TEOBIEFY_ZSTD')) issue,
        ];
        expect(warnings.map((i) => i.level), [
          ConfigIssueLevel.warning,
        ], reason: both ? 'withTeobiefy too' : 'profiles only');
        expect(
          app.config.section<TeobiefyProfilesConfig>().zstdStored,
          isFalse,
        );
      } finally {
        await app.shutdown();
        base.deleteSync(recursive: true);
      }
    }
  });

  group('the config check of the keys given in code', () {
    Future<List<ConfigIssue>> issues(
      ApplicationBuilder Function(ApplicationBuilder builder) setup, [
      Map<String, String> env = const {},
    ]) async {
      final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      final app = setup(
        Application.configure(basePath: base.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env}),
      ).create();
      await app.boot();
      try {
        return [
          for (final check in app.configChecks)
            for (final issue in check(app.env, app.config))
              if (issue.message.contains('TEOBIEFY')) issue,
        ];
      } finally {
        await app.shutdown();
        base.deleteSync(recursive: true);
      }
    }

    final keys = {'v1': _php.key, 'v2': _php.key};

    test(
      'keys without the id of the one in use: the variable is named',
      () async {
        final found = await issues(
          (b) => b.withTeobiefyProfiles(keys: keys, signingKeys: keys),
        );
        expect(found.map((i) => i.message), [
          allOf(contains('TEOBIEFY_ENCRYPTION_ACTIVE_KID'), contains('v1, v2')),
          contains('TEOBIEFY_SIGNING_ACTIVE_KID'),
        ]);
        expect('$found', isNot(contains(_php.key)));
      },
    );

    test('an id that no key has', () async {
      final found = await issues((b) => b.withTeobiefyProfiles(keys: keys), {
        'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v3',
      });
      expect(
        found.single.message,
        allOf(
          contains('TEOBIEFY_ENCRYPTION_ACTIVE_KID=v3'),
          contains('v1, v2'),
        ),
      );
    });

    test('a key of a length no cipher or signature takes is named, by its '
        'id and never by its value', () async {
      final hex = 'ab' * 32;
      final found = await issues(
        (b) => b.withTeobiefyProfiles(
          keys: {...keys, 'v3': hex},
          signingKeys: {'s1': 'too short', 's2': hex},
        ),
        {
          'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v1',
          'TEOBIEFY_SIGNING_ACTIVE_KID': 's2',
          'TEOBIEFY_ENCRYPTION_KEY': 'short as well',
        },
      );
      expect(found.map((i) => i.message), [
        allOf(contains('TEOBIEFY_ENCRYPTION_KEY, keys v3'), contains('32')),
        contains('signingKeys s1'),
      ]);
      expect({for (final i in found) i.level}, {ConfigIssueLevel.warning});
      for (final secret in [hex, 'too short', 'short as well']) {
        expect('$found', isNot(contains(secret)));
      }
    });

    test('a key of .env of such a length too', () async {
      final found = await issues(
        (b) => b.withTeobiefyProfiles(
          keys: {'v1': _php.key},
          keysFromEnv: (env) => {'v2': env.string('TEOBIEFY_KEY_V2')},
          signingKeysFromEnv: (env) => {'s1': env.string('TEOBIEFY_KEY_S1')},
        ),
        {
          'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v1',
          'TEOBIEFY_SIGNING_ACTIVE_KID': 's1',
          'TEOBIEFY_KEY_V2': 'short',
          'TEOBIEFY_KEY_S1': 'short',
        },
      );
      expect(found.map((i) => i.message), [
        contains('keys v2 '),
        contains('signingKeys s1 '),
      ]);
    });

    test('keys that a hook puts into the given map before the first '
        'use', () async {
      final keys = <String, String>{};
      final signingKeys = <String, String>{};
      final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v1',
            'TEOBIEFY_SIGNING_ACTIVE_KID': 's1',
          })
          .withTeobiefyProfiles(keys: keys, signingKeys: signingKeys)
          .withBindings((_) {
            keys['v1'] = _php.key;
            signingKeys['s1'] = _php.signingKey;
          })
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      keys['v1'] = _php.key;
      signingKeys['s1'] = _php.signingKey;
      final profiles = app.container.make<TeobiefyProfiles>();
      expect(profiles.encryption.active().$1, 'v1');
      expect(profiles.signing.active().$1, 's1');
    });

    test('the keys that were checked are in use, whatever becomes of the map '
        'that keysFromEnv gave', () async {
      final given = {'v1': _php.key};
      final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v1',
          })
          .withTeobiefyProfiles(keysFromEnv: (_) => given)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      given.clear();
      final profiles = app.container.make<TeobiefyProfiles>();
      expect(profiles.encryption.active().$1, 'v1');
    });

    test('keys of .env, by id, beside those given in code', () async {
      final calls = <String>[];
      ApplicationBuilder setup(ApplicationBuilder builder) =>
          builder.withTeobiefyProfiles(
            keys: {'v1': _php.key},
            keysFromEnv: (env) {
              calls.add('keys');
              return {'v2': env.string('TEOBIEFY_ENCRYPTION_KEY_V2')};
            },
            signingKeysFromEnv: (env) {
              calls.add('signing keys');
              return {'s1': env.string('TEOBIEFY_SIGNING_KEY_S1')};
            },
          );
      final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      addTearDown(() => base.deleteSync(recursive: true));
      File('${base.path}/.env').writeAsStringSync(
        'APP_ENV=testing\n'
        'DB_DATABASE=:memory:\n'
        'TEOBIEFY_ENCRYPTION_ACTIVE_KID=v2\n'
        'TEOBIEFY_ENCRYPTION_KEY_V2=${_php.key}\n'
        'TEOBIEFY_SIGNING_ACTIVE_KID=s1\n'
        'TEOBIEFY_SIGNING_KEY_S1=${_php.signingKey}\n',
      );
      final app = setup(Application.configure(basePath: base.path)).create();
      await app.boot();
      addTearDown(app.shutdown);
      final profiles = app.container.make<TeobiefyProfiles>();
      expect(profiles.encryption.active().$1, 'v2');
      expect(profiles.signing.active().$1, 's1');
      expect(
        profiles.encryption.resolve('v1'),
        TeobiefyKeyRing.decodeMaterial(_php.key),
        reason: 'for the bodies written before v2',
      );
      expect(calls, [
        'keys',
        'signing keys',
      ], reason: 'what is checked is used');

      // One that is missing stops the boot, by its name.
      File('${base.path}/.env').deleteSync();
      final without = setup(
        Application.configure(basePath: base.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'}),
      ).create();
      await expectLater(
        without.boot(),
        throwsA(predicate((e) => '$e'.contains('TEOBIEFY_ENCRYPTION_KEY_V2'))),
      );
    });

    test('nothing to say: an id of a key, the single key, no keys', () async {
      expect(
        await issues((b) => b.withTeobiefyProfiles(keys: keys), {
          'TEOBIEFY_ENCRYPTION_ACTIVE_KID': 'v2',
        }),
        isEmpty,
      );
      expect(
        await issues((b) => b.withTeobiefyProfiles(keys: keys), {
          'TEOBIEFY_ENCRYPTION_KEY': _php.key,
        }),
        isEmpty,
      );
      expect(await issues((b) => b.withTeobiefyProfiles()), isEmpty);
    });
  });

  group('replay protection', () {
    late Directory base;
    late Application app;

    setUp(() async {
      base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      app = Application.configure(basePath: base.path).withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
        'CACHE_STORE': 'memory',
      }).create();
      await app.boot();
    });

    tearDown(() async {
      Clock.restore();
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('a body works once, and only inside the window', () async {
      await app.run(() async {
        final profiles = _profiles(
          replay: true,
          store: app.container.make<CacheManager>().store(),
        );
        final body = await profiles.transformResponse({
          'data': {'a': 1},
        }, TeobiefyProfile.encrypted);
        expect(await profiles.decodeRequest(body, TeobiefyProfile.encrypted), {
          'a': 1,
        });
        expect(
          profiles.decodeRequest(body, TeobiefyProfile.encrypted),
          throwsA(isA<TeobiefyReplayDetected>()),
        );

        final stale = await profiles.transformResponse({
          'data': {'a': 2},
        }, TeobiefyProfile.encrypted);
        Clock.travelTo(Clock.now().add(const Duration(seconds: 301)));
        expect(
          profiles.decodeRequest(stale, TeobiefyProfile.encrypted),
          throwsA(isA<TeobiefyReplayDetected>()),
        );
      });
    });
  });

  group('zstdEncoder (#776)', () {
    // A frame no stored-block writer makes from {"a":1}: a marker.
    final marker = TeobiefyCrypto.zstdFrame(utf8.encode('{"marker":true}'));
    final json = utf8.encode(jsonEncode({'a': 1}));

    test(
      'compressed and compressed_signed carry the encoder\'s frame',
      () async {
        final seen = <List<int>>[];
        final profiles = _profiles(
          minCompress: 1,
          zstdEncoder: (data) {
            seen.add(data);
            return marker;
          },
        );
        final compressed = await profiles.transformResponse({
          'data': {'a': 1},
        }, TeobiefyProfile.compressed);
        expect(base64.decode(compressed['data_comp']! as String), marker);
        expect(compressed['compression'], 'zstd');
        final signed = await profiles.transformResponse({
          'data': {'a': 1},
        }, TeobiefyProfile.compressedSigned);
        expect(base64.decode(signed['data_comp']! as String), marker);
        // The signature covers the frame the encoder wrote.
        expect(
          await profiles.decodeRequest(
            signed,
            TeobiefyProfile.compressedSigned,
          ),
          {'marker': true},
        );
        expect(seen, [json, json]);
      },
    );

    test('compressed_encrypted seals the encoder\'s frame', () async {
      final profiles = _profiles(minCompress: 1, zstdEncoder: (_) => marker);
      final envelope = await profiles.transformResponse({
        'data': {'a': 1},
      }, TeobiefyProfile.compressedEncrypted);
      expect(envelope['compression'], 'zstd');
      expect(
        await profiles.decodeRequest(
          envelope,
          TeobiefyProfile.compressedEncrypted,
        ),
        {'marker': true},
      );
    });

    test('not asked below min_bytes', () async {
      var asked = 0;
      final envelope = await _profiles(
        zstdEncoder: (data) {
          asked++;
          return marker;
        },
      ).transformResponse({'data': 'x'}, TeobiefyProfile.compressed);
      expect(envelope['compression'], 'none');
      expect(asked, 0);
    });

    test('the default is TeobiefyCrypto.zstdFrame, byte for byte', () async {
      final profiles = TeobiefyProfiles(
        const TeobiefyProfilesConfig(minCompressBytes: 1),
        encryption: TeobiefyKeyRing(legacyKey: _php.key),
        signing: TeobiefyKeyRing(legacyKey: _php.signingKey),
      );
      expect(profiles.zstdEncoder, same(TeobiefyCrypto.zstdFrame));
      final envelope = await profiles.transformResponse({
        'data': {'a': 1},
      }, TeobiefyProfile.compressed);
      expect(
        base64.decode(envelope['data_comp']! as String),
        TeobiefyCrypto.zstdFrame(json),
      );
    });

    for (final (kind, encoder) in <(String, TeobiefyZstdEncoder)>[
      ('raw JSON', (data) => data),
      ('no bytes', (_) => Uint8List(0)),
    ]) {
      test('an encoder that returns $kind falls back', () async {
        final envelope = await _profiles(minCompress: 1, zstdEncoder: encoder)
            .transformResponse({
              'data': {'a': 1},
            }, TeobiefyProfile.compressed);
        expect(
          base64.decode(envelope['data_comp']! as String),
          TeobiefyCrypto.zstdFrame(json),
        );
      });
    }

    test(
      'an encoder that throws falls back, also without a container',
      () async {
        final envelope =
            await _profiles(
              minCompress: 1,
              zstdEncoder: (_) => throw StateError('libzstd is not loaded'),
            ).transformResponse({
              'data': {'a': 1},
            }, TeobiefyProfile.compressed);
        expect(
          base64.decode(envelope['data_comp']! as String),
          TeobiefyCrypto.zstdFrame(json),
        );
      },
    );

    group('with TEOBIEFY_ZSTD', () {
      Future<List<int>> framed(TeobiefyProfiles profiles) async =>
          base64.decode(
            (await profiles.transformResponse({
                  'data': {'a': 1},
                }, TeobiefyProfile.compressed))['data_comp']!
                as String,
          );

      test('an encoder of the application wins over stored', () async {
        Uint8List encoder(Uint8List data) => marker;
        final profiles = _profiles(
          minCompress: 1,
          zstdStored: true,
          zstdEncoder: encoder,
        );
        expect(profiles.zstdEncoder, same(encoder));
        expect(await framed(profiles), marker);
      });

      test('without one, stored selects zstdStoredFrame', () async {
        final stored = _profiles(minCompress: 1, zstdStored: true);
        expect(stored.zstdEncoder, same(TeobiefyCrypto.zstdStoredFrame));
        expect(await framed(stored), TeobiefyCrypto.zstdStoredFrame(json));
      });

      for (final stored in [true, false]) {
        test('a failing encoder falls back to the '
            '${stored ? 'stored' : 'compressed'} writer', () async {
          final profiles = _profiles(
            minCompress: 1,
            zstdStored: stored,
            zstdEncoder: (_) => throw StateError('libzstd is not loaded'),
          );
          expect(
            await framed(profiles),
            stored
                ? TeobiefyCrypto.zstdStoredFrame(json)
                : TeobiefyCrypto.zstdFrame(json),
          );
        });
      }

      test('withTeobiefyProfiles: the same three rules', () async {
        Uint8List encoder(Uint8List data) => marker;
        for (final (given, setting, expected) in [
          (encoder, 'stored', encoder),
          (null, 'stored', TeobiefyCrypto.zstdStoredFrame),
          (null, 'compressed', TeobiefyCrypto.zstdFrame),
        ]) {
          final base = Directory.systemTemp.createTempSync('daravel_teobiefy');
          final app = Application.configure(basePath: base.path)
              .withEnv({
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'TEOBIEFY_ZSTD': setting,
              })
              .withTeobiefyProfiles(zstdEncoder: given)
              .create();
          await app.boot();
          try {
            expect(
              app.container.make<TeobiefyProfiles>().zstdEncoder,
              same(expected),
              reason: '$setting, ${given == null ? 'no' : 'an'} encoder',
            );
          } finally {
            await app.shutdown();
            base.deleteSync(recursive: true);
          }
        }
      });
    });

    group('withTeobiefyProfiles', () {
      late Directory base;
      late Application app;
      late TestClient client;

      Future<void> boot(TeobiefyZstdEncoder zstdEncoder) async {
        base = Directory.systemTemp.createTempSync('daravel_teobiefy');
        app = Application.configure(basePath: base.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'TEOBIEFY_ENCRYPTION_KEY': _php.key,
              'TEOBIEFY_SIGNING_KEY': _php.signingKey,
            })
            .withTeobiefyProfiles(
              responseProfiles: const {'packed': 'compressed'},
              zstdEncoder: zstdEncoder,
            )
            .withRouting(
              web: (router) => router.group(
                (r) => r.get(
                  '/packed',
                  (_) => Teobiefy.api(200, 'ok', [
                    for (var i = 0; i < 100; i++) {'id': i, 'name': 'row'},
                  ]),
                ),
                middleware: const ['teobiefy.profile'],
              ),
            )
            .create();
        await app.boot();
        client = TestClient(app);
      }

      tearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });

      test('the middleware answers with the encoder\'s frame', () async {
        await boot((_) => marker);
        final response = await client.get('/packed');
        response.assertOk();
        expect(response.jsonMap['compression'], 'zstd');
        expect(base64.decode(response.jsonMap['data_comp']! as String), marker);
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
            ('returns raw JSON', (data) => data, 'not a zstd frame'),
            ('returns no bytes', (_) => Uint8List(0), 'not a zstd frame'),
          ]) {
        test('an encoder that $kind falls back, with one warning', () async {
          await boot(encoder);
          final spy = await app.run(() async => Log.spy());
          for (var i = 0; i < 2; i++) {
            final response = await client.get('/packed');
            response.assertOk();
            final frame = base64.decode(
              response.jsonMap['data_comp']! as String,
            );
            expect(
              frame,
              TeobiefyCrypto.zstdFrame(
                zstdDecompress(frame, maxOutput: 1 << 20),
              ),
              reason: 'the stored-block frame',
            );
            expect(
              jsonDecode(
                utf8.decode(zstdDecompress(frame, maxOutput: 1 << 20)),
              ),
              hasLength(100),
            );
          }
          expect(spy.matching(LogLevel.warning, 'zstd encoder'), hasLength(1));
          expect(
            spy.matching(LogLevel.warning, 'zstd encoder').single.message,
            allOf(contains(says), isNot(contains('libzstd'))),
            reason: 'the type of the exception, not its message',
          );
        });
      }
    });
  });

  group('middleware', () {
    late Directory base;
    late Application app;
    late TestClient client;

    setUp(() async {
      base = Directory.systemTemp.createTempSync('daravel_teobiefy');
      app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'TEOBIEFY_ENCRYPTION_KEY': _php.key,
            'TEOBIEFY_SIGNING_KEY': _php.signingKey,
          })
          .withLogLevel(LogLevel.error)
          .withTeobiefyProfiles(
            responseProfiles: const {
              'secret/*': 'encrypted',
              'named': 'signed',
            },
            requestProfiles: const {'secret/*': 'encrypted'},
          )
          .withRouting(
            web: (router) => router.group((r) {
              r.post(
                '/secret/echo',
                (request) async => Teobiefy.api(200, 'ok', await request.all()),
              );
              r.get('/open', (_) => Teobiefy.api(200, 'ok', {'a': 1}));
              r
                  .get('/by-name', (_) => Teobiefy.api(200, 'ok', {'a': 1}))
                  .name('named');
              r
                  .get('/explicit', (_) => Teobiefy.api(200, 'ok', {'a': 1}))
                  .middleware(['teobiefy.profile:signed,plain']);
              r.get('/no-data', (_) => {'other': 1});
            }, middleware: const ['teobiefy.profile']),
          )
          .create();
      await app.boot();
      client = TestClient(app);
    });

    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('plain stays as it is', () async {
      expect((await client.get('/open')).jsonMap['data'], {'a': 1});
      expect((await client.get('/no-data')).jsonMap, {'other': 1});
    });

    test('a pattern on the path decrypts and encrypts', () async {
      final body = await app.run(
        () => App.make<TeobiefyProfiles>().transformResponse({
          'data': {'name': 'Ana'},
        }, TeobiefyProfile.encrypted),
      );
      final response = await client.post(
        '/secret/echo',
        json: {...body, 'clear': 'kept'},
      );
      response.assertOk();
      expect(response.jsonMap.containsKey('data'), isFalse);
      expect(response.jsonMap['status'], 200);
      final clear = await app.run(
        () => App.make<TeobiefyProfiles>().decodeRequest(
          response.jsonMap,
          TeobiefyProfile.encrypted,
        ),
      );
      expect(clear, {'clear': 'kept', 'name': 'Ana'});
    });

    test('a route name, and parameters over patterns', () async {
      expect((await client.get('/by-name')).jsonMap.containsKey('sig'), isTrue);
      expect(
        (await client.get('/explicit')).jsonMap.containsKey('sig'),
        isTrue,
      );
    });

    test(
      'a refusal follows the response profile, as api()->response()',
      () async {
        final refused = await client.post(
          '/secret/echo',
          json: {'data_enc': 'x'},
        );
        expect(refused.status, 406);
        expect(refused.jsonMap.containsKey('data_enc'), isTrue);
        expect(refused.jsonMap.containsKey('data'), isFalse);
      },
    );

    test('statuses as PayloadDecryptMiddleware answers', () async {
      final invalid = await client.post(
        '/secret/echo',
        json: {'data_enc': 'x'},
      );
      expect(invalid.status, 406);
      expect(invalid.jsonMap['message'], 'Invalid payload');
    });
  });

  test('profile names are config/teobiefy.php\'s', () {
    expect(
      TeobiefyProfile.from('compressed_encrypted'),
      isA<TeobiefyProfile>(),
    );
    expect(() => TeobiefyProfile.from('nope'), throwsArgumentError);
  });
}
