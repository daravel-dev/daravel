import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

/// What is sealed and what is taken in clear, whatever a handler or a client
/// writes, and how long a session lasts.
void main() {
  final key = base64.encode(List<int>.generate(32, (i) => i));
  late Application app;
  late int runs;

  Future<TeobiefyHandshake> handshake(TeobiefySessions sessions) async {
    final client = await X25519().newKeyPair();
    return sessions.establish(
      base64.encode((await client.extractPublicKey()).bytes),
    );
  }

  Future<void> boot({
    Map<String, String> env = const {},
    Map<String, String> requestProfiles = const {},
  }) async {
    runs = 0;
    Response work(Request request) {
      runs++;
      return Teobiefy.api(200, 'ok', {'secret': 'x'});
    }

    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:$key',
          'OPENSSL_KEY': key,
          'TEOBIEFY_ENCRYPTION_KEY': key,
          'TEOBIEFY_SIGNING_KEY': key,
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withTeobiefy()
        .withTeobiefyAesCbc()
        .withTeobiefyProfiles(requestProfiles: requestProfiles)
        .withRouting(
          apiPrefix: '',
          api: (r) {
            r.post('/sealed', work).middleware(const ['teobiefy']);
            r.post('/orders/{id}', work).middleware(const ['teobiefy.profile']);
            r.post('/files/{name}', work).middleware(const [
              'teobiefy.profile',
            ]);
            for (final middleware in _sealing) {
              r
                  .get('/as/${_name(middleware)}', (Request request) async {
                    final body =
                        (request.query['in'] == 'latin1' ? latin1 : utf8)
                            .encode(
                              request.query['body'] ??
                                  '{"status":200,"message":"é",'
                                      '"data":{"secret":"x"}}',
                            );
                    final coding = request.query['coding'];
                    return Response(
                      status: int.parse('${request.query['status'] ?? 200}'),
                      headers: Headers({
                        'content-type': '${request.query['type']}',
                        'x-kept': 'yes',
                        'content-encoding': ?coding,
                        'content-range': ?request.query['range'],
                      }),
                      body: BytesBody(
                        Uint8List.fromList(switch (coding) {
                          'gzip' || 'X-GZip' => gzip.encode(body),
                          'deflate' => zlib.encode(body),
                          _ => body,
                        }),
                      ),
                    );
                  })
                  .middleware([middleware]);
            }
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(Clock.restore);
  }

  Future<Response> send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    Map<String, String> query = const {},
    String? body,
  }) => app.handle(
    Request.fake(
      method: method,
      path: path,
      headers: {'content-type': 'application/json', ...headers},
      query: query,
      body: body,
    ),
  );

  for (final middleware in _sealing) {
    group(middleware, () {
      Future<Response> answer(
        String type, {
        String? coding,
        String? encoding,
        String? body,
        int? status,
        String? range,
      }) async {
        final session = await app.run(
          () => handshake(Teobiefy.service.sessions),
        );
        return send(
          'GET',
          '/as/${_name(middleware)}',
          headers: {TeobiefySessions.header: session.sessionId},
          query: {
            'type': type,
            'coding': ?coding,
            'in': ?encoding,
            'body': ?body,
            if (status != null) 'status': '$status',
            'range': ?range,
          },
        );
      }

      test('JSON is sealed however its type is written', () async {
        await boot();
        for (final type in const [
          'application/json',
          'Application/JSON; charset=utf-8',
          'application/vnd.api+JSON',
        ]) {
          final response = await answer(type);
          final text = await response.bodyText();
          expect(response.status, 200, reason: type);
          expect(text, allOf(contains('data_enc'), isNot(contains('secret'))));
        }
        final other = await answer('text/plain');
        expect(await other.bodyText(), contains('secret'));
      });

      test('JSON that is compressed already is unpacked and sealed', () async {
        await boot();
        for (final coding in const ['gzip', 'X-GZip', 'deflate', 'identity']) {
          final response = await answer('application/json', coding: coding);
          expect(response.status, 200, reason: coding);
          final json = jsonDecode(await response.bodyText());
          expect(json, containsPair('data_enc', isA<String>()));
          expect(json, isNot(contains('data')));
          expect(response.headers.first('x-kept'), 'yes');
          expect(
            response.headers.first('content-encoding'),
            anyOf(isNull, 'identity'),
          );
        }
      });

      test('JSON in a coding that is not known is no answer', () async {
        await boot();
        // `br`, and a `gzip` that is none.
        for (final coding in const ['br', 'gzip, br', 'GZIP']) {
          final response = await answer('application/json', coding: coding);
          expect(response.status, 500, reason: coding);
          expect(await response.bodyText(), isNot(contains('secret')));
        }
      });

      test('several JSON texts are no JSON: they leave as they are, compressed '
          'too', () async {
        await boot();
        const lines = '{"at":1}\n{"at":2}\n';
        for (final coding in const [null, 'gzip']) {
          final response = await answer(
            'application/x-ndjson',
            coding: coding,
            body: lines,
          );
          expect(response.status, 200, reason: '$coding');
          expect(response.headers.first('content-encoding'), coding);
          final body = await response.bodyBytes();
          expect(utf8.decode(coding == null ? body : gzip.decode(body)), lines);
        }
      });

      test('a part of a JSON file is no answer', () async {
        await boot();
        for (final part in const ['{"status":200,"da', '{"secret":"x"}']) {
          final response = await answer(
            'application/json',
            body: part,
            status: 206,
            range: 'bytes 0-15/44',
          );
          expect(response.status, 500, reason: part);
          expect(await response.bodyText(), isNot(contains('secret')));
        }
      });

      test('a whole JSON answer is sealed whatever its status is', () async {
        await boot();
        for (final status in const [203, 206, 422]) {
          final response = await answer('application/json', status: status);
          expect(response.status, status);
          final json = jsonDecode(await response.bodyText());
          expect(json, containsPair('data_enc', isA<String>()));
          expect(json, isNot(contains('data')));
        }
      });

      test('JSON that is not UTF-8 is no answer', () async {
        await boot();
        for (final coding in const [null, 'gzip']) {
          final response = await answer(
            'application/json; charset=iso-8859-1',
            coding: coding,
            encoding: 'latin1',
          );
          expect(response.status, 500, reason: '$coding');
          expect(await response.bodyText(), isNot(contains('secret')));
        }
      });
    });
  }

  test(
    'strict: a body that is not sealed is refused, whatever it is',
    () async {
      await boot(env: {'LIBSODIUM_STRICT_PAYLOAD': 'true'});
      final session = await app.run(() => handshake(Teobiefy.service.sessions));
      for (final body in const [
        '{"a":1}',
        '[1,2,3]',
        '"text"',
        '42',
        'false',
      ]) {
        final response = await send(
          'POST',
          '/sealed',
          headers: {TeobiefySessions.header: session.sessionId},
          body: body,
        );
        expect((response.status, runs), (406, 0), reason: body);
        final keyless = await send('POST', '/sealed', body: body);
        expect((keyless.status, runs), (409, 0), reason: body);
      }
      for (final body in const [null, '{}', '[]', '""']) {
        runs = 0;
        final response = await send(
          'POST',
          '/sealed',
          headers: {TeobiefySessions.header: session.sessionId},
          body: body,
        );
        expect((response.status, runs), (200, 1), reason: '$body');
      }
    },
  );

  test('a clear body that is no object is taken when not strict', () async {
    await boot();
    final session = await app.run(() => handshake(Teobiefy.service.sessions));
    final response = await send(
      'POST',
      '/sealed',
      headers: {TeobiefySessions.header: session.sessionId},
      body: '[1,2,3]',
    );
    expect((response.status, runs), (200, 1));
    // Without a key for the answer.
    final keyless = await send('POST', '/sealed', body: '[1,2,3]');
    expect((keyless.status, runs), (409, 2));
  });

  test('a profile is that of the path the router reads', () async {
    await boot(
      requestProfiles: {
        'orders/7': 'signed',
        '/files/a b': 'signed',
        '/files/a/b': 'signed',
      },
    );
    for (final path in const [
      '/orders/7',
      '/orders/7/',
      '/orders/%37',
      '/files/a%20b',
      '/files/a%20b/',
    ]) {
      final response = await send('POST', path, body: '{"a":1}');
      expect((response.status, runs), (406, 0), reason: path);
    }
    for (final path in const [
      '/orders/8',
      '/orders/77',
      '/files/orders%2F7',
      // One segment, `a/b`.
      '/files/a%2Fb',
    ]) {
      runs = 0;
      final response = await send('POST', path, body: '{"a":1}');
      expect((response.status, runs), (200, 1), reason: path);
    }
  });

  for (final store in const ['process', 'memory']) {
    test('the nonces used are not pushed out of the cache: $store', () async {
      await boot(
        env: {'CACHE_STORE': store, 'CACHE_PROCESS_MAX_ENTRIES': '10'},
      );
      await app.run(() async {
        final sessions = Teobiefy.service.sessions;
        final nonce = TeobiefyCrypto.nonce();
        expect(await sessions.useNonce('legacy', nonce), isTrue);
        final cache = Cache.store('process');
        for (var i = 0; i < 20; i++) {
          await cache.put('page:$i', i);
        }
        expect(await cache.get<int>('page:0'), isNull);
        expect(await sessions.useNonce('legacy', nonce), isFalse);
      });
    });
  }

  test('a cache that all servers share keeps the nonces too', () async {
    await boot(env: {'CACHE_STORE': 'database'});
    await app.run(() async {
      await const CreateCacheTable().up(await Schema.builder());
      await Teobiefy.service.sessions.useNonce(
        'legacy',
        TeobiefyCrypto.nonce(),
      );
      expect(await DB.table('cache').count(), 1);
    });
  });

  group('a session', () {
    final start = DateTime.utc(2026, 12, 30, 6);
    late CacheRepository cache;
    late TeobiefySessions sessions;
    late String id;

    setUp(() async {
      addTearDown(Clock.restore);
      Clock.travelTo(start);
      cache = CacheRepository(MemoryStore());
      sessions = TeobiefySessions(cache);
      id = (await handshake(sessions)).sessionId;
    });

    /// For how many minutes it is found, asked every [minutes].
    Future<int> lasts(int minutes) async {
      for (var after = minutes; ; after += minutes) {
        Clock.travelTo(start.add(Duration(minutes: after)));
        if (await sessions.find(id) == null) {
          return after - minutes;
        }
        if (after > 3000) {
          return after;
        }
      }
    }

    test('ends when it was not used for its ttl', () async {
      expect(await lasts(31), 0);
    });

    test('that is used lives for four times its ttl', () async {
      expect(await lasts(10), 110);
      expect(await cache.has('libsodium:session-key:$id'), isFalse);
    });

    for (final (begun, whole, times) in const [
      ('here', true, [25, 50, 75, 100]),
      ('here', false, [25, 50, 75, 100]),
      ('there', false, [25, 50, 75, 100, 125]),
    ]) {
      test('begun $begun ends when another application keeps it on, '
          '${whole ? 'with' : 'without'} its time', () async {
        await boot(env: {'CACHE_STORE': 'database'});
        await app.run(() async {
          await const CreateCacheTable().up(await Schema.builder());
          Clock.travelTo(start);
          final sessions = Teobiefy.service.sessions;
          final id = begun == 'here'
              ? (await handshake(sessions)).sessionId
              : 'ab' * 32;
          final key = 'libsodium:session-key:$id';
          const ttl = Duration(minutes: 30);
          if (begun == 'there') {
            final half = base64.encode(Uint8List(32));
            await Cache.put(key, {'rx': half, 'tx': half}, ttl: ttl);
          }
          final found = <int>[];
          for (var after = 25; after <= 200; after += 25) {
            Clock.travelTo(start.add(Duration(minutes: after)));
            if (await sessions.find(id) != null) {
              found.add(after);
            }
            Clock.travelTo(start.add(Duration(minutes: after + 5)));
            final stored = await Cache.get<Map<String, Object?>>(key);
            if (stored != null) {
              await Cache.put(key, {
                for (final field in stored.entries)
                  if (whole || field.key != 'at') field.key: field.value,
              }, ttl: ttl);
            }
          }
          expect(found, times);
        });
      });
    }

    test('knows a body it has seen for as long as it lives', () async {
      final nonce = TeobiefyCrypto.nonce();
      expect(await sessions.useNonce(id, nonce), isTrue);
      for (var after = 10; after <= 110; after += 10) {
        Clock.travelTo(start.add(Duration(minutes: after)));
        expect(await sessions.find(id), isNotNull, reason: '$after');
        expect(await sessions.useNonce(id, nonce), isFalse, reason: '$after');
      }
    });

    test('of an earlier version counts from its first use', () async {
      cache = CacheRepository(MemoryStore());
      sessions = TeobiefySessions(cache);
      await cache.put('libsodium:session-key:$id', {
        'rx': base64.encode(Uint8List(32)),
        'tx': base64.encode(Uint8List(32)),
      });
      expect(await lasts(10), 120);
    });
  });
}

const _sealing = [
  'teobiefy',
  'teobiefy.aes',
  'teobiefy.profile:encrypted,plain',
];

String _name(String middleware) => middleware.replaceAll(RegExp('[^a-z]'), '');
