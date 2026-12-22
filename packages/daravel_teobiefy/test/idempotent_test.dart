import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

/// `.idempotent()` behind the middleware that open sealed bodies. A body may
/// be sent once, so a client seals each try anew: the bytes differ, and the
/// request is the same.
void main() {
  late Application app;
  late int runs;

  /// Seals an input as a client does, with a fresh nonce, by path.
  late Map<String, Future<Map<String, Object?>> Function(Map<String, Object?>)>
  seal;
  late String session;

  final key = base64.encode(List<int>.generate(32, (i) => i));

  Future<void> boot([Map<String, String> env = const {}]) async {
    runs = 0;
    Future<Response> store(Request request) async {
      final input = await request.all();
      return Response.json({
        'order': ++runs,
        'item': input['item'],
      }, status: 201);
    }

    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:$key',
          'CACHE_STORE': 'process',
          'OPENSSL_KEY': key,
          'TEOBIEFY_ENCRYPTION_KEY': key,
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withTeobiefy()
        .withTeobiefyAesCbc()
        .withTeobiefyProfiles()
        .withRouting(
          apiPrefix: '',
          api: (r) {
            r.post('/session', store).idempotent().middleware(const [
              'teobiefy',
            ]);
            r.post('/aes', store).idempotent().middleware(const [
              'teobiefy.aes:decrypt',
            ]);
            r.post('/profile', store).idempotent().middleware(const [
              'teobiefy.profile:plain,encrypted',
            ]);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);

    final client = await X25519().newKeyPair();
    final made = await app.run(
      () async => Teobiefy.service.sessions.establish(
        base64.encode((await client.extractPublicKey()).bytes),
      ),
    );
    session = made.sessionId;
    final keys = await TeobiefyCrypto.clientSessionKeys(
      client,
      base64.decode(made.serverPublicKey),
    );
    seal = {
      '/session': (input) async {
        final nonce = TeobiefyCrypto.nonce();
        return {
          'data_enc': base64.encode(
            await TeobiefyCrypto.seal(
              utf8.encode(jsonEncode(input)),
              keys.tx,
              nonce,
            ),
          ),
          'nonce': base64.encode(nonce),
        };
      },
      '/aes': (input) => TeobiefyAesCbc.fromKey(key).encrypt(input),
      '/profile': (input) => app.run(
        () => App.make<TeobiefyProfiles>().transformResponse({
          'data': input,
        }, TeobiefyProfile.encrypted),
      ),
    };
  }

  Future<Response> send(String path, Map<String, Object?> body) => app.handle(
    Request.fake(
      method: 'POST',
      path: path,
      json: body,
      headers: {
        if (path == '/session') TeobiefySessions.header: session,
        'idempotency-key': 'key-1',
      },
    ),
  );

  for (final path in ['/session', '/aes', '/profile']) {
    test('$path: a body sealed anew gets the first answer', () async {
      await boot();
      const input = {
        'item': 'tea',
        'lines': [1, 2],
      };
      final first = await send(path, await seal[path]!(input));
      expect(first.status, 201);
      final again = await send(path, await seal[path]!(input));
      expect(again.status, 201);
      expect(again.headers['idempotency-replayed'], 'true');
      expect(jsonDecode(await again.bodyText()), {'order': 1, 'item': 'tea'});
      expect(runs, 1);
    });

    test('$path: another input, sealed or beside it in clear, is a 422, not '
        'the answer', () async {
      await boot();
      expect(
        (await send(path, await seal[path]!(const {'item': 'tea'}))).status,
        201,
      );
      for (final other in [
        await seal[path]!(const {'item': 'coffee'}),
        {
          ...await seal[path]!(const {'item': 'tea'}),
          'gift': true,
        },
      ]) {
        expect((await send(path, other)).status, 422);
      }
      expect(runs, 1);
    });
  }

  test('a file beside the sealed body is compared, also when nothing else in '
      'clear is let through', () async {
    await boot(const {'LIBSODIUM_STRICT_PAYLOAD': 'true'});
    Future<Response> upload(String content) async => app.handle(
      Request.fake(
        method: 'POST',
        path: '/session',
        form: (await seal['/session']!(const {'item': 'tea'}))
            .cast<String, String>(),
        files: {'photo': UploadedFile.fake.withContent('a.txt', content)},
        headers: {TeobiefySessions.header: session, 'idempotency-key': 'key-1'},
      ),
    );
    expect((await upload('one')).status, 201);
    expect((await upload('one')).headers['idempotency-replayed'], 'true');
    expect((await upload('two')).status, 422);
    expect(runs, 1);
  });
}
