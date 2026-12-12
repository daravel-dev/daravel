import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const int limit = phpSerializeMaxDepth;
const String id = 'SessionWithANestedPayloadOfFortyChars001';
final String token = 't' * 40;

/// [depth] arrays, each the only entry of the one around it, around `N;`.
String nestedArrays(int depth) => '${'a:1:{i:0;' * depth}N;${'}' * depth}';

/// [depth] lists, each the only item of the one around it, around null.
Object? nestedLists(int depth) {
  Object? value;
  for (var i = 0; i < depth; i++) {
    value = <Object?>[value];
  }
  return value;
}

/// A JSON object nested [depth] levels, the object itself being the first.
Map<String, Object?> nestedJson(int depth) {
  var value = <String, Object?>{'a': 'x'};
  for (var i = 1; i < depth; i++) {
    value = {'a': value};
  }
  return value;
}

/// How deep the arrays and objects of [value] nest along their last
/// entries.
int depthOf(Object? value) {
  var depth = 0;
  var current = value;
  while (true) {
    switch (current) {
      case List<Object?>() when current.isNotEmpty:
        current = current.last;
      case Map<Object?, Object?>() when current.isNotEmpty:
        current = current.values.last;
      default:
        return depth;
    }
    depth++;
  }
}

/// A stored session whose `cart` makes the attributes nest [depth] levels.
String payload(int depth) =>
    'a:2:{s:6:"_token";s:40:"$token";s:4:"cart";${nestedArrays(depth - 1)}}';

/// Stored sessions with a length that is below zero or past the end of the
/// text.
final Map<String, String> badLengths = {
  'a string length below zero': 's:-1:"";',
  'a string length below zero, with content': 's:-5:"hello";',
  'a string length of the largest integer': 's:9223372036854775807:"";',
  'a string length near the largest integer': 's:9223372036854775800:"abc";',
  'a string length past the end': 's:9:"abc";',
  'a class-name length below zero': 'O:-1:"A":0:{}',
  'a class-name length of the largest integer':
      'O:9223372036854775807:"A":0:{}',
  'the length of an array key below zero': 'a:1:{s:-1:"";i:1;}',
  'the length of a property name below zero': 'O:1:"A":1:{s:-2:"p";i:1;}',
  'a length below zero inside a session':
      'a:2:{s:6:"_token";s:40:"$token";s:4:"cart";s:-1:"";}',
};

void main() {
  late ArraySessionHandler handler;

  setUp(() {
    handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
  });

  /// The session of [id] once it read what the store holds.
  Future<Session> started({Encrypter? encrypter}) async {
    final session = Session(
      name: 's',
      handler: handler,
      id: id,
      encrypter: encrypter,
    );
    await session.start();
    return session;
  }

  /// The attributes the store holds for [id].
  Map<Object?, Object?> stored() =>
      phpUnserialize(handler.payloads[id]!)! as Map<Object?, Object?>;

  group('a stored session nested to phpSerializeMaxDepth', () {
    test('is read, and written back', () async {
      await handler.write(id, payload(limit));
      final session = await started();
      expect(session.token, token);
      expect(depthOf(session.all), limit);

      await session.save();
      expect(depthOf(stored()['cart']), limit - 1);
      final next = await started();
      expect(next.token, token);
      expect(depthOf(next.all['cart']), limit - 1);
    });

    test('is read and written back with an encrypted store', () async {
      final encrypter = Encrypter.fromAppKey(Encrypter.generateKey());
      await handler.write(id, await encrypter.encrypt(payload(limit)));
      final session = await started(encrypter: encrypter);
      expect(depthOf(session.all), limit);
      await session.save();
      expect(
        depthOf((await started(encrypter: encrypter)).all['cart']),
        limit - 1,
      );
    });
  });

  group('a stored session nested deeper', () {
    test('starts empty, and its stored payload is replaced when the session '
        'is saved', () async {
      for (final depth in [limit + 1, limit * 2]) {
        await handler.write(id, payload(depth));
        final session = await started();
        expect(session.all.keys, ['_token'], reason: '$depth');
        expect(session.token, isNot(token), reason: '$depth');
        // Nothing was written by reading.
        expect(handler.payloads[id], payload(depth), reason: '$depth');

        session.put('name', 'Jane');
        await session.save();
        expect(handler.payloads[id], isNot(contains('cart')));
        expect(stored()['_token'], session.token, reason: '$depth');
        expect(stored()['name'], 'Jane', reason: '$depth');
        expect(stored().containsKey('cart'), isFalse, reason: '$depth');
        expect((await started()).token, session.token, reason: '$depth');
      }
    });

    test('starts empty with an encrypted store', () async {
      final encrypter = Encrypter.fromAppKey(Encrypter.generateKey());
      await handler.write(id, await encrypter.encrypt(payload(limit + 1)));
      final session = await started(encrypter: encrypter);
      expect(session.all.keys, ['_token']);
      expect(session.token, isNot(token));
    });
  });

  group('attributes nested deeper than phpSerializeMaxDepth', () {
    test('are not saved: ArgumentError, and the stored session keeps what '
        'it held', () async {
      await handler.write(
        id,
        'a:2:{s:6:"_token";s:40:"$token";s:4:"name";s:4:"Jane";}',
      );
      final before = handler.payloads[id];
      final session = await started();
      expect(session.get<String>('name'), 'Jane');

      // The attributes are one level themselves.
      session.put('cart', nestedLists(limit));
      await expectLater(session.save(), throwsArgumentError);
      expect(handler.payloads[id], before);

      // One level less is saved.
      session.put('cart', nestedLists(limit - 1));
      await session.save();
      expect(depthOf(stored()['cart']), limit - 1);
      expect(stored()['name'], 'Jane');
    });
  });

  group('a stored session with a length below zero or past the end', () {
    for (final MapEntry(key: name, value: text) in badLengths.entries) {
      test('starts empty: $name', () async {
        await handler.write(id, text);
        final session = await started();
        expect(session.all.keys, ['_token']);
        expect(session.token, isNot(token));
      });

      test('starts empty with an encrypted store: $name', () async {
        final encrypter = Encrypter.fromAppKey(Encrypter.generateKey());
        // What `Crypt::encrypt(serialize($attributes))` stores, with the
        // text as the attributes, and with the text where the serialized
        // string is expected.
        for (final payload in [
          await encrypter.encrypt(text),
          await encrypter.encryptString(text),
        ]) {
          await handler.write(id, payload);
          final session = await started(encrypter: encrypter);
          expect(session.all.keys, ['_token']);
          expect(session.token, isNot(token));
        }
      });
    }
  });

  group('through the session middleware', () {
    late Directory base;
    late Application app;
    late TestClient client;

    ArraySessionHandler store() =>
        app.container.make<SessionManager>().handler as ArraySessionHandler;

    /// The `name=value` of the session cookie a response sets.
    String cookieOf(TestResponse response) => response.headers
        .all('set-cookie')
        .firstWhere((line) => line.startsWith('my_app_session='))
        .split(';')
        .first;

    setUp(() async {
      base = Directory.systemTemp.createTempSync('daravel_session_depth');
      app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_NAME': 'My App',
            'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'array',
          })
          .withLogLevel(LogLevel.critical)
          .withSession()
          .withRouting(
            // The routes name what they run, without the CSRF check of the
            // web group.
            webMiddleware: const [],
            web: (router) => router.group((r) {
              r.post('/name', (Request request) async {
                request.session.put('name', 'Jane');
                return {'id': request.session.id};
              });
              r.get('/name', (Request request) async {
                return {
                  'id': request.session.id,
                  'name': request.session.get<String>('name'),
                };
              });
              // The input, inside three maps of the application's own.
              r.post('/draft', (Request request) async {
                request.session.put('draft', {
                  'form': {
                    'fields': {'input': await request.all()},
                  },
                });
                return {'id': request.session.id};
              });
              r.post('/sealed', (Request request) async {
                final sealed = await Crypt.encrypt({
                  'form': {
                    'fields': {'input': await request.all()},
                  },
                });
                return {'depth': depthOf(await Crypt.decrypt<Object?>(sealed))};
              });
              r.post('/deep', (Request request) async {
                request.session.put('cart', nestedLists(limit));
                return {'id': request.session.id};
              });
            }, middleware: const ['encrypt_cookies', 'session']),
          )
          .create();
      await app.boot();
      client = TestClient(app);
    });

    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('a JSON body of 511 levels, inside three maps of the application, '
        'is kept in the session and encrypted', () async {
      const headers = {'accept': 'application/json'};
      final draft = await client.post(
        '/draft',
        json: nestedJson(511),
        headers: headers,
      );
      expect(draft.status, 200);
      final kept =
          phpUnserialize(store().payloads[draft.jsonMap['id']]!)!
              as Map<Object?, Object?>;
      // The attributes, three maps, and the 511 levels of the body.
      expect(depthOf(kept['draft']), 3 + 511);

      final sealed = await client.post(
        '/sealed',
        json: nestedJson(511),
        headers: headers,
      );
      expect(sealed.status, 200);
      expect(sealed.jsonMap['depth'], 3 + 511);
    });

    test('attributes nested deeper are a 500, and the stored session keeps '
        'what it held', () async {
      const headers = {'accept': 'application/json'};
      final first = await client.post('/name', headers: headers);
      expect(first.status, 200);
      final sessionId = first.jsonMap['id']! as String;
      final cookie = cookieOf(first);
      final before = store().payloads[sessionId];
      expect(before, contains('Jane'));

      final deep = await client.post(
        '/deep',
        headers: {...headers, 'cookie': cookie},
      );
      expect(deep.status, 500);
      expect(deep.jsonMap, {'message': 'Server Error'});
      expect(store().payloads[sessionId], before);

      final after = await client.get(
        '/name',
        headers: {...headers, 'cookie': cookie},
      );
      expect(after.jsonMap, {'id': sessionId, 'name': 'Jane'});
    });
  });
}
