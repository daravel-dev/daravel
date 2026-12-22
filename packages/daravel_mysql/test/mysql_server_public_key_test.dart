@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/src/mysql_client/caching_sha2_auth.dart';
import 'package:test/test.dart';

/// An RSA public key that is not the server's.
const String _otherKey = '''
-----BEGIN PUBLIC KEY-----
MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAvd9/Tolc3pXbOe1bVLsC
F4vWGFcZHMA4bnfVVH9eFs6zIN1qRxOQq8EIs8LP7BSrBtlq9ueSKCZrPmpSFNNa
O9h0tH0fu8d0zwYEjxQfvGBM13eSj1Ez8iPww5TR8JYZNZYVEAl44u4eSYb/o+Qc
jD+zi0eQHUwLQw/lHSxZcBNChNNYDsVvang2pBFFczZSR/2ao8R8uG9I2EVhm32/
I6tKId0xbpH2fJ3p2YrbzxMrd3D8Jm4DS5KEq+88XBMAsgUO712VwSXTUtjq8Whb
thtT/07g7B7tVc4gAeiZ1Ih36LTtBnTrmRtz0o2cs4rPxF1/j6X1KFDyEVPLbR6V
HQIDAQAB
-----END PUBLIC KEY-----
''';

/// #853: the server's RSA public key pinned for `caching_sha2_password`
/// over a connection without TLS (`DB_MYSQL_SERVER_PUBLIC_KEY`), and the
/// key's retrieval turned off (`DB_MYSQL_PUBLIC_KEY_RETRIEVAL`).
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mysql_key_'));
  tearDown(() => dir.deleteSync(recursive: true));

  String file(String name, String content) {
    final path = '${dir.path}${Platform.pathSeparator}$name';
    File(path).writeAsStringSync(content);
    return path;
  }

  MySqlDriver driver(
    Map<String, Object?> options, {
    String host = '127.0.0.1',
    int port = 3306,
    String? username,
    String? password,
    String database = 'daravel_test',
  }) => MySqlDriver.fromConfig(
    'mysql',
    ConnectionConfig(
      driver: 'mysql',
      database: database,
      host: host,
      port: port,
      username: username,
      password: password,
      options: {'pool': 1, 'connect_timeout': '10', ...options},
    ),
  );

  test('a key given to the driver directly meets the same rules, and the '
      'client refuses a modulus under 1024 bits', () {
    List<int> der(int tag, List<int> content) => [
      tag,
      if (content.length < 0x80) content.length else ...[0x81, content.length],
      ...content,
    ];
    // 512 bits: odd, with a usable exponent, too short.
    final short =
        '-----BEGIN RSA PUBLIC KEY-----\n'
        '${base64.encode(der(0x30, [
          ...der(0x02, [0x00, 0xc5, ...List.filled(62, 0x5a), 0x01]),
          ...der(0x02, [0x01, 0x00, 0x01]),
        ]))}\n'
        '-----END RSA PUBLIC KEY-----\n';
    expect(
      () => MySqlDriver(host: 'h', database: 'd', serverPublicKey: short),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('[mysql]'),
        ),
      ),
    );
    expect(
      () => MySqlDriver(host: 'h', database: 'd', serverPublicKey: 'not a key'),
      throwsA(isA<ConfigException>()),
    );
    expect(
      MySqlDriver(
        host: 'h',
        database: 'd',
        serverPublicKey: _otherKey,
      ).serverPublicKey,
      _otherKey.trim(),
    );
    // The key block alone is kept: text around it, a second block after.
    expect(
      MySqlDriver(
        host: 'h',
        database: 'd',
        serverPublicKey: 'the server key:\n$_otherKey\n$_otherKey',
      ).serverPublicKey,
      _otherKey.trim(),
    );
    expect(
      () => buildCachingSha2EncryptedPassword(
        'pw',
        Uint8List.fromList(List.filled(20, 7)),
        short,
      ),
      throwsFormatException,
    );
  });

  test('the key and the retrieval reach the pool as configured', () {
    final key = file('server.pem', _otherKey);
    bool retrieves(Map<String, Object?> options) =>
        driver(options).retrievesServerPublicKey;

    expect(
      driver({'server_public_key': key}).serverPublicKey,
      _otherKey.trim(),
    );
    expect(driver({}).serverPublicKey, isNull);
    expect(driver({}).allowPublicKeyRetrieval, isNull);
    // Without TLS: asked of the server unless a key is pinned or it is off.
    expect(retrieves({}), isTrue, reason: 'as before');
    expect(retrieves({'server_public_key': key}), isFalse);
    expect(retrieves({'public_key_retrieval': 'false'}), isFalse);
    expect(retrieves({'public_key_retrieval': false}), isFalse);
    expect(retrieves({'public_key_retrieval': 'true'}), isTrue);
    expect(
      retrieves({'server_public_key': key, 'public_key_retrieval': '1'}),
      isTrue,
      reason: 'allowed, although the pinned key is used first',
    );
    // Over TLS the password goes through TLS: never asked of the server.
    expect(retrieves({'sslmode': 'require'}), isFalse);
    expect(
      retrieves({'sslmode': 'require', 'public_key_retrieval': 'true'}),
      isFalse,
    );
  });

  test('a file without an RSA public key, or a retrieval that is not a '
      'boolean, is refused when the driver is made', () {
    expect(
      () => driver({'server_public_key': file('bad.pem', 'not a key')}),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('DB_MYSQL_SERVER_PUBLIC_KEY'),
        ),
      ),
    );
    expect(
      () => driver({
        'server_public_key': '${dir.path}${Platform.pathSeparator}none.pem',
      }),
      throwsA(isA<ConfigException>()),
    );
    expect(
      () => driver({'public_key_retrieval': 'sometimes'}),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('DB_MYSQL_PUBLIC_KEY_RETRIEVAL'),
        ),
      ),
    );
  });

  group('MySQL 8 without TLS, on a cold password cache', () {
    final url = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];
    if (url == null || url.isEmpty) {
      test('skipped: DARAVEL_TEST_MYSQL_ROOT not set', () {}, skip: true);
      return;
    }
    final uri = Uri.parse(url);
    final root = uri.userInfo.split(':');
    final database = uri.path.replaceFirst('/', '');
    const user = 'key853';
    const secret = 'pinned-853';
    late MySqlDriver admin;
    late String serverKey;
    var mariadb = false;

    setUpAll(() async {
      admin = driver(
        {},
        host: uri.host,
        port: uri.port,
        username: root.first,
        password: Uri.decodeComponent(root[1]),
        database: database,
      );
      await admin.connect();
      final version = await admin.select('SELECT VERSION() AS v');
      if ('${version.single['v']}'.toLowerCase().contains('mariadb')) {
        mariadb = true;
        return;
      }
      final status = await admin.select(
        "SHOW STATUS LIKE 'Caching_sha2_password_rsa_public_key'",
      );
      serverKey = status.single['Value']! as String;
      await admin.unprepared("DROP USER IF EXISTS '$user'@'%'");
      await admin.unprepared(
        "CREATE USER '$user'@'%' IDENTIFIED WITH caching_sha2_password "
        "BY '$secret'",
      );
      await admin.unprepared("GRANT SELECT ON $database.* TO '$user'@'%'");
    });

    tearDownAll(() async {
      if (!mariadb) {
        await admin.unprepared("DROP USER IF EXISTS '$user'@'%'");
      }
      await admin.close();
    });

    /// Logs in as the test account after emptying the server's password
    /// cache, so that `caching_sha2_password` wants the full password.
    Future<void> cold(Map<String, Object?> options) async {
      await admin.unprepared('FLUSH PRIVILEGES');
      final login = driver(
        {'sslmode': 'disable', ...options},
        host: uri.host,
        port: uri.port,
        username: user,
        password: secret,
        database: database,
      );
      try {
        await login.connect();
        expect(await login.select('SELECT 1 AS one'), [
          {'one': 1},
        ]);
      } finally {
        await login.close();
      }
    }

    test('the pinned key logs in without asking the server for one', () async {
      if (mariadb) {
        return markTestSkipped('MariaDB has no caching_sha2_password');
      }
      final key = file('server.pem', serverKey);
      await cold({'server_public_key': key, 'public_key_retrieval': 'false'});
      await cold({'server_public_key': key});
    });

    test("a key that is not the server's is refused", () async {
      if (mariadb) {
        return markTestSkipped('MariaDB has no caching_sha2_password');
      }
      await expectLater(
        cold({'server_public_key': file('other.pem', _otherKey)}),
        throwsA(
          predicate(
            (Object e) => '$e'.contains('Access denied'),
            "the server's refusal (1045): it could not decrypt the password",
          ),
        ),
      );
    });

    test('with retrieval off and no key the login is refused; by default '
        'the key is still asked of the server', () async {
      if (mariadb) {
        return markTestSkipped('MariaDB has no caching_sha2_password');
      }
      await expectLater(
        cold({'public_key_retrieval': 'false'}),
        throwsA(
          predicate(
            (Object e) => '$e'.contains('caching_sha2_password'),
            'an error naming caching_sha2_password',
          ),
        ),
      );
      await cold({});
    });
  });
}
