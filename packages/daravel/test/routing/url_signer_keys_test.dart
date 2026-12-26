import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `APP_KEY` values as Laravel's `key:generate` writes them.
final String keyA = 'base64:${base64.encode(List<int>.filled(32, 7))}';
final String keyB = 'base64:${base64.encode(List<int>.filled(32, 9))}';

/// What Daravel 1.28 signed with: the decoded bytes of the key.
String decodedSignature(String appKey, String data) => Hmac(
  sha256,
  base64.decode(appKey.substring('base64:'.length)),
).convert(utf8.encode(data)).toString();

List<int> keyBytes(String appKey) =>
    base64.decode(appKey.substring('base64:'.length));

Uri u(String pathAndQuery) => Uri.parse('http://localhost$pathAndQuery');

void main() {
  group('Laravel interop (the key as written, prefix included)', () {
    // Laravel 12/13 `URL::signedRoute('download', ['file' => 'report.pdf',
    // 'v' => 2, 'expires' => 4102444800], absolute: false)` with
    // APP_KEY=keyA: the parameters are ksorted, and the signature is
    // hash_hmac('sha256', '/download/report.pdf?expires=4102444800&v=2',
    // 'base64:BwcH...'). Computed with PHP's hash_hmac and checked with
    // `openssl dgst -sha256 -hmac`.
    const laravelSigned =
        '/download/report.pdf?expires=4102444800&v=2&signature='
        '83d6a2d1a220cdb1a3d22b6574a33b4f2abc3668ab017fa78f3af18b25896409';

    // URL::signedRoute(..., absolute: false) of Laravel 12.75, which writes a
    // `|` in a path as it is and one in the query as `%7C`.
    test('a path with a | that Laravel signed verifies', () {
      final signer = UrlSigner.fromAppKey(
        'base64:MDEyMzQ1Njc4OWFiY2RlZmdoaWprbG1ub3BxcnN0dXY=',
      );
      const signature =
          '5cf5b49a984980bf82b4478b9391565f8608d2a1248a15ae77eb51a26b0e2733';
      for (final path in ['/files/a|b.pdf', '/files/a%7Cb.pdf']) {
        expect(
          signer.verify(Uri.parse('$path?x=1%7C2&signature=$signature')),
          isTrue,
          reason: path,
        );
      }
      expect(
        signer.verify(Uri.parse('/files/a|c.pdf?x=1%7C2&signature=$signature')),
        isFalse,
      );
      expect(signer.verify(Uri.parse(signer.sign('/files/a|b.pdf'))), isTrue);
    });

    test('a URL Laravel signed verifies', () {
      expect(keyA, 'base64:BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=');
      final signer = UrlSigner.fromAppKey(keyA);
      expect(signer.verify(u(laravelSigned), now: DateTime.utc(2030)), isTrue);
    });

    test('a URL Laravel signed is refused once expired or tampered', () {
      final signer = UrlSigner.fromAppKey(keyA);
      expect(signer.verify(u(laravelSigned), now: DateTime.utc(2101)), isFalse);
      expect(
        signer.verify(
          u(laravelSigned.replaceFirst('v=2', 'v=3')),
          now: DateTime.utc(2030),
        ),
        isFalse,
      );
      expect(
        UrlSigner.fromAppKey(keyB)
            .verify(u(laravelSigned), now: DateTime.utc(2030)),
        isFalse,
      );
    });

    test('Daravel signs what Laravel signed:relative verifies', () {
      // hash_hmac('sha256', '/download/report.pdf?v=2', keyA)
      expect(
        UrlSigner.fromAppKey(keyA).sign('/download/report.pdf?v=2'),
        '/download/report.pdf?v=2&signature='
        '7a4617e29ab5a986b72450b65dec5f14d021857ffbadcc9b142567c8adc72ee6',
      );
    });

    test('a key without the base64: prefix is used as written', () {
      const text = 'a plain text key of thirty-two b';
      final expected = Hmac(
        sha256,
        utf8.encode(text),
      ).convert(utf8.encode('/x')).toString();
      expect(UrlSigner.fromAppKey(text).sign('/x'), '/x?signature=$expected');
      expect(
        UrlSigner.fromAppKey(text).verify(u('/x?signature=$expected')),
        isTrue,
      );
    });
  });

  group('URLs signed before the upgrade', () {
    test('a signature over the decoded key (1.28) still verifies', () {
      final old = '/download/report.pdf?v=2';
      final url = '$old&signature=${decodedSignature(keyA, old)}';
      // 1.28 computed this exact value.
      expect(
        decodedSignature(keyA, old),
        '4a0b35a564473c16b1b47b318047dc733e4fd754db27be87e2b703728996b604',
      );
      expect(UrlSigner.fromAppKey(keyA).verify(u(url)), isTrue);
      expect(
        UrlSigner.fromAppKey(keyB, previousKeys: [keyA]).verify(u(url)),
        isTrue,
      );
      expect(UrlSigner.fromAppKey(keyB).verify(u(url)), isFalse);
    });

    test('signWithDecodedKey signs as 1.28 did', () {
      final signer = UrlSigner.fromAppKey(keyA, signWithDecodedKey: true);
      expect(
        signer.sign('/download/report.pdf?v=2'),
        '/download/report.pdf?v=2&signature='
        '4a0b35a564473c16b1b47b318047dc733e4fd754db27be87e2b703728996b604',
      );
      // It still verifies what the default signs, and the other way round.
      final raw = UrlSigner.fromAppKey(keyA).sign('/a');
      expect(signer.verify(u(raw)), isTrue);
      expect(UrlSigner.fromAppKey(keyA).verify(u(signer.sign('/a'))), isTrue);
    });
  });

  group('APP_PREVIOUS_KEYS', () {
    test('a URL signed with a previous key verifies after rotation', () {
      final before = UrlSigner.fromAppKey(keyA).sign('/files/1?v=2');
      final rotated = UrlSigner.fromAppKey(keyB, previousKeys: [keyA]);
      expect(rotated.verify(u(before)), isTrue);
      expect(UrlSigner.fromAppKey(keyB).verify(u(before)), isFalse);
    });

    test('every previous key is tried, blank entries are skipped', () {
      final keyC = 'base64:${base64.encode(List<int>.filled(32, 3))}';
      final before = UrlSigner.fromAppKey(keyC).sign('/files/1');
      final rotated = UrlSigner.fromAppKey(
        keyB,
        previousKeys: [keyA, '', '  ', keyC],
      );
      expect(rotated.verify(u(before)), isTrue);
      // A blank entry is no key: an empty HMAC key is one anybody has.
      for (final blank in ['', '  ']) {
        final forged = UrlSigner(utf8.encode(blank)).sign('/files/1');
        expect(rotated.verify(u(forged)), isFalse, reason: '"$blank"');
      }
    });

    test('a previous key that is not a 32-byte key is skipped, in both '
        'forms', () {
      // Each with the HMAC keys an attacker could guess from it: the text
      // as written and what it decodes to.
      final weak = <String, List<List<int>>>{
        'base64:': [utf8.encode('base64:'), const <int>[]],
        'base64:AA==': [
          utf8.encode('base64:AA=='),
          const <int>[0],
        ],
        'base64:!!bad': [utf8.encode('base64:!!bad')],
        'base64:${base64.encode(List<int>.filled(31, 5))}': [
          utf8.encode('base64:${base64.encode(List<int>.filled(31, 5))}'),
          List<int>.filled(31, 5),
        ],
        'base64:${base64.encode(List<int>.filled(33, 5))}': [
          utf8.encode('base64:${base64.encode(List<int>.filled(33, 5))}'),
          List<int>.filled(33, 5),
        ],
        'short raw key': [utf8.encode('short raw key')],
      };
      final before = UrlSigner.fromAppKey(keyA).sign('/x');
      for (final MapEntry(key: previous, value: forms) in weak.entries) {
        final skipped = <int>[];
        final signer = UrlSigner.fromAppKey(
          keyB,
          previousKeys: ['', previous, keyA],
          onSkippedPreviousKey: skipped.add,
        );
        expect(skipped, [2], reason: previous);
        for (final form in forms) {
          final forged = UrlSigner(form).sign('/x');
          expect(signer.verify(u(forged)), isFalse, reason: previous);
        }
        expect(signer.verify(u(before)), isTrue, reason: previous);
      }
    });

    test('a previous key that is mostly zero bytes is skipped: HMAC pads '
        'a key with zeros, so it is the empty key or close to it', () {
      final oneThenZeros = [7, ...List<int>.filled(31, 0)];
      final weak = <String, List<List<int>>>{
        'base64:${base64.encode(List<int>.filled(32, 0))}': [
          const <int>[],
          List<int>.filled(32, 0),
        ],
        String.fromCharCodes(List<int>.filled(32, 0)): [
          const <int>[],
          List<int>.filled(32, 0),
        ],
        'base64:${base64.encode(oneThenZeros)}': [
          oneThenZeros,
          const <int>[7],
        ],
        // 15 bytes before the zeros: one short of the bound.
        'base64:${base64.encode([...List<int>.filled(15, 3), ...List<int>.filled(17, 0)])}':
            [List<int>.filled(15, 3)],
      };
      for (final MapEntry(key: previous, value: forms) in weak.entries) {
        final skipped = <int>[];
        final signer = UrlSigner.fromAppKey(
          keyB,
          previousKeys: [previous],
          onSkippedPreviousKey: skipped.add,
        );
        expect(skipped, [1], reason: previous);
        for (final form in [...forms, utf8.encode(previous)]) {
          final forged = UrlSigner(form).sign('/x');
          expect(signer.verify(u(forged)), isFalse, reason: previous);
        }
      }
    });

    test('a random key that ends in zero bytes still counts', () {
      // 16 bytes before the zeros: the bound itself.
      final sixteen = [...List<int>.filled(16, 3), ...List<int>.filled(16, 0)];
      final endsInZero = [...List<int>.generate(31, (i) => i * 7 + 1), 0];
      for (final bytes in [sixteen, endsInZero]) {
        final key = 'base64:${base64.encode(bytes)}';
        final skipped = <int>[];
        final signer = UrlSigner.fromAppKey(
          keyB,
          previousKeys: [key],
          onSkippedPreviousKey: skipped.add,
        );
        expect(skipped, isEmpty, reason: key);
        expect(signer.verify(u(UrlSigner(bytes).sign('/x'))), isTrue);
        expect(signer.verify(u(UrlSigner.fromAppKey(key).sign('/x'))), isTrue);
      }
    });

    test('a 32-byte previous key without the prefix verifies as written', () {
      const text = 'a plain text key of thirty-two b';
      final skipped = <int>[];
      final signer = UrlSigner.fromAppKey(
        keyB,
        previousKeys: [text],
        onSkippedPreviousKey: skipped.add,
      );
      expect(skipped, isEmpty);
      expect(signer.verify(u(UrlSigner.fromAppKey(text).sign('/x'))), isTrue);
    });

    test('no signer verifies with an empty or all-zero key', () {
      const empty = <int>[];
      final zeros = List<int>.filled(32, 0);
      final forged = UrlSigner(empty).sign('/x');
      expect(UrlSigner(empty).verify(u(forged)), isFalse);
      expect(UrlSigner(zeros).verify(u(forged)), isFalse);
      expect(UrlSigner(zeros).verify(u(UrlSigner(zeros).sign('/x'))), isFalse);
      expect(
        UrlSigner(keyBytes(keyB), previousKeys: [zeros]).verify(u(forged)),
        isFalse,
      );
      expect(UrlSigner.fromAppKey('').verify(u(forged)), isFalse);
      // An all-zero APP_KEY verifies in neither form, its own URLs included:
      // its text is a placeholder anybody can copy.
      final zeroKey = 'base64:${base64.encode(zeros)}';
      final signer = UrlSigner.fromAppKey(zeroKey);
      expect(signer.verify(u(forged)), isFalse);
      expect(signer.verify(u(signer.sign('/x'))), isFalse);
      expect(
        signer.verify(u(UrlSigner(utf8.encode(zeroKey)).sign('/x'))),
        isFalse,
      );
    });

    test('new URLs are signed with the current key', () {
      final rotated = UrlSigner.fromAppKey(keyB, previousKeys: [keyA]);
      final fresh = rotated.sign('/files/1');
      expect(UrlSigner.fromAppKey(keyB).verify(u(fresh)), isTrue);
      expect(UrlSigner.fromAppKey(keyA).verify(u(fresh)), isFalse);
    });

    test('a previous key does not revive an expired or tampered URL', () {
      final before = UrlSigner.fromAppKey(keyA)
          .sign('/files/1?v=2', expires: DateTime.utc(2030));
      final rotated = UrlSigner.fromAppKey(keyB, previousKeys: [keyA]);
      expect(rotated.verify(u(before), now: DateTime.utc(2029)), isTrue);
      expect(rotated.verify(u(before), now: DateTime.utc(2031)), isFalse);
      expect(
        rotated.verify(
          u(before.replaceFirst('v=2', 'v=3')),
          now: DateTime.utc(2029),
        ),
        isFalse,
      );
    });

    test('a host-bound URL signed with a previous key verifies', () {
      final before = UrlSigner.fromAppKey(keyA)
          .sign('/export', host: 'one.example.test');
      final rotated = UrlSigner.fromAppKey(keyB, previousKeys: [keyA]);
      expect(rotated.verify(u(before), host: 'one.example.test'), isTrue);
      expect(rotated.verify(u(before), host: 'two.example.test'), isFalse);
    });

    test('the byte constructor takes previous keys too', () {
      final a = List<int>.filled(32, 7);
      final b = List<int>.filled(32, 9);
      final before = UrlSigner(a).sign('/x');
      expect(UrlSigner(b, previousKeys: [a]).verify(u(before)), isTrue);
      expect(UrlSigner(b).verify(u(before)), isFalse);
      expect(UrlSigner(a).verify(u(UrlSigner(b).sign('/x'))), isFalse);
      final forged = UrlSigner(const <int>[]).sign('/x');
      expect(
        UrlSigner(b, previousKeys: [const <int>[]]).verify(u(forged)),
        isFalse,
      );
    });
  });

  group('the application', () {
    Future<Application> boot(Map<String, String> env) async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_URL': 'http://localhost:8000',
            ...env,
          })
          .withRouting(
            api: (r) {
              r.get('/secret', (_) => 'top').name('secret').middleware([
                'signed',
              ]);
            },
          )
          .create();
      await app.boot();
      return app;
    }

    Future<int> status(Application app, String path) async =>
        (await app.handle(Request.fake(path: path))).status;

    test('relative URLs signed before a rotation keep working', () async {
      final before = await boot({'APP_KEY': keyA});
      final relative = before.router.signedUrl('secret', absolute: false);
      final expiring = before.router.signedUrl(
        'secret',
        absolute: false,
        expires: const Duration(minutes: 5),
      );
      await before.shutdown();
      expect(relative, startsWith('/api/secret?signature='));

      final rotated = await boot({
        'APP_KEY': keyB,
        'APP_PREVIOUS_KEYS': '$keyA,',
      });
      addTearDown(rotated.shutdown);
      expect(await status(rotated, relative), 200);
      expect(await status(rotated, expiring), 200);
      final fresh = rotated.router.signedUrl('secret', absolute: false);
      expect(await status(rotated, fresh), 200);
      expect(await status(rotated, '/api/secret'), 403);

      final forgotten = await boot({'APP_KEY': keyB});
      addTearDown(forgotten.shutdown);
      expect(await status(forgotten, relative), 403);
      expect(await status(forgotten, fresh), 200);
    });

    test('a weak previous key is skipped with a warning that does not '
        'show it', () async {
      final old = 'base64:${base64.encode(List.generate(32, (i) => i + 1))}';
      final logs = Directory.systemTemp.createTempSync('signer-keys-');
      addTearDown(() => logs.deleteSync(recursive: true));
      final app = await boot({
        'APP_KEY': keyB,
        'APP_PREVIOUS_KEYS': 'base64:!!bad,,base64:,$old',
        'LOG_CHANNEL': 'daily',
        'LOG_PATH': logs.path,
      });
      final before = await boot({'APP_KEY': old});
      final relative = before.router.signedUrl('secret', absolute: false);
      await before.shutdown();
      expect(await status(app, relative), 200);
      for (final key in [const <int>[], utf8.encode('base64:')]) {
        final sig = Hmac(sha256, key).convert(utf8.encode('/api/secret'));
        expect(await status(app, '/api/secret?signature=$sig'), 403);
      }
      await app.shutdown();
      final written = [
        for (final file in logs.listSync(recursive: true).whereType<File>())
          file.readAsStringSync(),
      ].join();
      expect(written, contains('APP_PREVIOUS_KEYS: key 1 '));
      // Counted in the variable as written, the empty entry included.
      expect(written, contains('APP_PREVIOUS_KEYS: key 3 '));
      expect(written, isNot(contains('APP_PREVIOUS_KEYS: key 2 ')));
      expect(written, isNot(contains('APP_PREVIOUS_KEYS: key 4 ')));
      expect(written, isNot(contains('!!bad')));
    });

    test('an all-zero APP_KEY verifies nothing, and boot says so', () async {
      final logs = Directory.systemTemp.createTempSync('signer-zero-');
      addTearDown(() => logs.deleteSync(recursive: true));
      final app = await boot({
        'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 0))}',
        'LOG_CHANNEL': 'daily',
        'LOG_PATH': logs.path,
      });
      final own = app.router.signedUrl('secret', absolute: false);
      expect(await status(app, own), 403);
      final empty = Hmac(
        sha256,
        const <int>[],
      ).convert(utf8.encode('/api/secret'));
      expect(await status(app, '/api/secret?signature=$empty'), 403);
      await app.shutdown();
      final written = [
        for (final file in logs.listSync(recursive: true).whereType<File>())
          file.readAsStringSync(),
      ].join();
      expect(
        written,
        contains(
          'Config: APP_KEY is all zero bytes, so signed URLs do not verify; '
          'set a key with `dartisan key:generate`.',
        ),
      );

      final good = Directory.systemTemp.createTempSync('signer-good-');
      addTearDown(() => good.deleteSync(recursive: true));
      // A key with a zero byte in it is no all-zero key.
      final someZero = [...List<int>.generate(31, (i) => i * 7 + 1), 0];
      final fine = await boot({
        'APP_KEY': 'base64:${base64.encode(someZero)}',
        'LOG_CHANNEL': 'daily',
        'LOG_PATH': good.path,
      });
      await fine.shutdown();
      final quiet = [
        for (final file in good.listSync(recursive: true).whereType<File>())
          file.readAsStringSync(),
      ].join();
      expect(quiet, isNot(contains('all zero bytes')));
    });

    test('signs with the key as written, or decoded when told', () async {
      final app = await boot({'APP_KEY': keyA});
      addTearDown(app.shutdown);
      expect(
        app.router.signedUrl('secret', absolute: false),
        '/api/secret?signature='
        '${Hmac(sha256, utf8.encode(keyA)).convert(utf8.encode('/api/secret'))}',
      );
      expect(
        await status(
          app,
          '/api/secret?signature=${decodedSignature(keyA, '/api/secret')}',
        ),
        200,
      );

      final optedOut = await boot({
        'APP_KEY': keyA,
        'SIGNED_URL_DECODED_KEY': 'true',
      });
      addTearDown(optedOut.shutdown);
      expect(
        optedOut.router.signedUrl('secret', absolute: false),
        '/api/secret?signature=${decodedSignature(keyA, '/api/secret')}',
      );
    });
  });
}
