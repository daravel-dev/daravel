import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// An RSA public key as MySQL writes it (SubjectPublicKeyInfo).
const String _spki = '''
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

/// The same key in PKCS#1 (`BEGIN RSA PUBLIC KEY`).
const String _pkcs1 = '''
-----BEGIN RSA PUBLIC KEY-----
MIIBCgKCAQEAvd9/Tolc3pXbOe1bVLsCF4vWGFcZHMA4bnfVVH9eFs6zIN1qRxOQ
q8EIs8LP7BSrBtlq9ueSKCZrPmpSFNNaO9h0tH0fu8d0zwYEjxQfvGBM13eSj1Ez
8iPww5TR8JYZNZYVEAl44u4eSYb/o+QcjD+zi0eQHUwLQw/lHSxZcBNChNNYDsVv
ang2pBFFczZSR/2ao8R8uG9I2EVhm32/I6tKId0xbpH2fJ3p2YrbzxMrd3D8Jm4D
S5KEq+88XBMAsgUO712VwSXTUtjq8WhbthtT/07g7B7tVc4gAeiZ1Ih36LTtBnTr
mRtz0o2cs4rPxF1/j6X1KFDyEVPLbR6VHQIDAQAB
-----END RSA PUBLIC KEY-----
''';

/// An EC public key: PEM, but not RSA.
const String _ec = '''
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEMOi+oD6Ew7K0GbaAMLf/0SUrfelb
GRqeYJQHUzTgOStwbpsoUpnkAwZz3VEUnnMHhgY5/IsAU2OZVKaMMk03bQ==
-----END PUBLIC KEY-----
''';

/// #853: the server's RSA public key pinned for MySQL without TLS
/// (`DB_MYSQL_SERVER_PUBLIC_KEY`), and key retrieval turned off
/// (`DB_MYSQL_PUBLIC_KEY_RETRIEVAL`).
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mysql_key_'));
  tearDown(() => dir.deleteSync(recursive: true));

  String file(String name, String content) {
    final path = p.join(dir.path, name);
    File(path).writeAsStringSync(content);
    return path;
  }

  DatabaseConfig config(Map<String, String> env) =>
      DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv');

  test('the settings reach the mysql and mariadb connections, unset stays '
      'null, and DB_URL can give them', () {
    final set = config(const {
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
      'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'false',
    });
    for (final name in ['mysql', 'mariadb']) {
      final options = set.connections[name]!.options;
      expect(options['server_public_key'], '/etc/mysql/public_key.pem');
      expect(options['public_key_retrieval'], 'false');
    }
    expect(
      set.connections['pgsql']!.options.keys,
      isNot(
        anyOf(contains('server_public_key'), contains('public_key_retrieval')),
      ),
    );
    final unset = config(const {}).connections['mysql']!.options;
    expect(unset['server_public_key'], isNull);
    expect(unset['public_key_retrieval'], isNull);
    const url =
        'mysql://u@h/db?server_public_key=%2Fkeys%2Fdb.pem&public_key_retrieval=0';
    final fromUrl = ConnectionConfig.fromUrl(url).options;
    expect(fromUrl['server_public_key'], '/keys/db.pem');
    expect(fromUrl['public_key_retrieval'], '0');
    expect(
      ConnectionConfig.fromUrl('mysql://u@h/db').options.keys,
      isNot(
        anyOf(contains('server_public_key'), contains('public_key_retrieval')),
      ),
    );
    expect(
      config(const {'DB_URL': url})
          .connections['mysql']!
          .options['server_public_key'],
      '/keys/db.pem',
    );
  });

  test('publicKeyRetrievalOption reads a boolean, unset or blank is null', () {
    bool? of(Object? value) =>
        DatabaseConfig.publicKeyRetrievalOption(value, connection: 'mysql');
    expect(of(null), isNull);
    expect(of(''), isNull);
    expect(of('  '), isNull);
    for (final yes in <Object>[true, 1, 'true', 'TRUE', ' 1 ', 'yes', 'on']) {
      expect(of(yes), isTrue, reason: '$yes');
    }
    for (final no in <Object>[false, 0, 'false', 'False', '0', 'no', 'off']) {
      expect(of(no), isFalse, reason: '$no');
    }
    for (final bad in <Object>['maybe', '2', 3]) {
      expect(
        () => of(bad),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('DB_MYSQL_PUBLIC_KEY_RETRIEVAL'),
              contains('[mysql]'),
              contains('"$bad"'),
            ),
          ),
        ),
        reason: '$bad',
      );
    }
  });

  group('serverPublicKeyOption', () {
    String? of(Object? path) =>
        DatabaseConfig.serverPublicKeyOption(path, connection: 'mysql');

    test('gives the PEM of an RSA public key, in either form', () {
      expect(of(file('spki.pem', _spki)), _spki);
      expect(of(file('pkcs1.pem', _pkcs1)), _pkcs1);
      expect(of(' ${file('padded.pem', _spki)} '), _spki);
      expect(of(null), isNull);
      expect(of('  '), isNull);
    });

    test('refuses a file it cannot read, or one that holds no RSA public '
        'key, naming the setting and the file', () {
      final cases = <String, String>{
        p.join(dir.path, 'missing.pem'): 'cannot be read',
        file('ec.pem', _ec): 'not an RSA public key',
        file('text.pem', 'hello'): 'not an RSA public key',
        file('empty.pem', ''): 'not an RSA public key',
        file(
          'garbage.pem',
          '-----BEGIN PUBLIC KEY-----\n!!!\n-----END PUBLIC KEY-----\n',
        ): 'not an RSA public key',
        file('private.pem', _spki.replaceAll('PUBLIC KEY', 'PRIVATE KEY')):
            'not an RSA public key',
        file('cut.pem', _spki.substring(0, _spki.length ~/ 2)):
            'not an RSA public key',
      };
      for (final MapEntry(key: path, value: says) in cases.entries) {
        expect(
          () => of(path),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('DB_MYSQL_SERVER_PUBLIC_KEY'),
                contains('[mysql]'),
                contains(path),
                contains(says),
              ),
            ),
          ),
          reason: p.basename(path),
        );
      }
    });
  });

  group('the DER of the key', () {
    List<int> der(int tag, List<int> content) {
      final n = content.length;
      return [
        tag,
        if (n < 0x80)
          n
        else if (n < 0x100) ...[
          0x81,
          n,
        ] else ...[
          0x82,
          n >> 8,
          n & 0xff,
        ],
        ...content,
      ];
    }

    List<int> seq(List<List<int>> children) =>
        der(0x30, [for (final c in children) ...c]);
    final modulus = der(0x02, [0x00, 0xc5, ...List.filled(30, 0x5a), 0x01]);
    final exponent = der(0x02, [0x01, 0x00, 0x01]);
    final rsaOid = der(0x06, [
      0x2a,
      0x86,
      0x48,
      0x86,
      0xf7,
      0x0d,
      0x01,
      0x01,
      0x01,
    ]);
    final ecOid = der(0x06, [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]);
    List<int> spki(
      List<int> oid,
      List<int> key, {
      int unused = 0,
      List<int> after = const [],
    }) => seq([
      seq([oid, der(0x05, [])]),
      der(0x03, [unused, ...key]),
      ...[if (after.isNotEmpty) after],
    ]);
    String pem(List<int> bytes, {String label = 'PUBLIC KEY', String? end}) =>
        '-----BEGIN $label-----\n${base64.encode(bytes)}\n'
        '-----END ${end ?? label}-----\n';
    String? of(String content) => DatabaseConfig.serverPublicKeyOption(
      file('key.pem', content),
      connection: 'mysql',
    );
    final pkcs1 = seq([modulus, exponent]);

    test('a key built by hand passes, in either form', () {
      expect(of(pem(pkcs1, label: 'RSA PUBLIC KEY')), isNotNull);
      expect(of(pem(spki(rsaOid, pkcs1))), isNotNull);
    });

    test('a malformed key is refused', () {
      final cases = <String, String>{
        'an EC algorithm': pem(spki(ecOid, pkcs1)),
        'unused bits in the key': pem(spki(rsaOid, pkcs1, unused: 1)),
        'an element after the key': pem(spki(rsaOid, pkcs1, after: exponent)),
        'bytes after the key in its bit string': pem(
          spki(rsaOid, [...pkcs1, 0x00]),
        ),
        'bytes after the outer sequence': pem([...spki(rsaOid, pkcs1), 0]),
        'a third integer': pem(
          seq([modulus, exponent, exponent]),
          label: 'RSA PUBLIC KEY',
        ),
        'one integer': pem(seq([modulus]), label: 'RSA PUBLIC KEY'),
        'an even modulus': pem(
          seq([
            der(0x02, [0x00, 0xc5, 0x02]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'a negative modulus': pem(
          seq([
            der(0x02, [0xc5, 0x01]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an even exponent': pem(
          seq([
            modulus,
            der(0x02, [0x02]),
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an empty modulus': pem(
          seq([der(0x02, []), exponent]),
          label: 'RSA PUBLIC KEY',
        ),
        'a length of five bytes': pem([0x30, 0x85, 0, 0, 0, 0, 1, 0]),
        'a length of nine bytes': pem([0x30, 0x89, ...List.filled(9, 0xff), 0]),
        'a modulus that is not an INTEGER': pem(
          seq([
            der(0x04, [0x00, 0xc5, ...List.filled(30, 0x5a), 0x01]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'a length longer than the bytes': pem([0x30, 0x10, 0x02, 0x01, 0x01]),
        'a long length cut short': pem([0x30, 0x82, 0x01]),
        'PKCS#1 in a PUBLIC KEY block': pem(pkcs1),
        'SubjectPublicKeyInfo in an RSA PUBLIC KEY block': pem(
          spki(rsaOid, pkcs1),
          label: 'RSA PUBLIC KEY',
        ),
        'blocks that do not match': pem(
          pkcs1,
          label: 'RSA PUBLIC KEY',
          end: 'PUBLIC KEY',
        ),
        'base64 that is not':
            '-----BEGIN PUBLIC KEY-----\nA===\n'
            '-----END PUBLIC KEY-----\n',
      };
      for (final MapEntry(key: what, value: content) in cases.entries) {
        expect(
          () => of(content),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains('not an RSA public key'),
            ),
          ),
          reason: what,
        );
      }
    });
  });

  test('the boot check reports a bad value on a MySQL or MariaDB default '
      'connection only', () {
    Iterable<ConfigIssue> check(Map<String, String> env) {
      final repository = ConfigRepository()
        ..register<DatabaseConfig>(config(env));
      return DatabaseConfig.check(Env.fromMap(env), repository);
    }

    final good = file('good.pem', _spki);
    final bad = file('bad.pem', _ec);
    for (final driver in ['mysql', 'mariadb']) {
      for (final (env, says) in [
        ({'DB_MYSQL_SERVER_PUBLIC_KEY': bad}, 'DB_MYSQL_SERVER_PUBLIC_KEY'),
        (
          {'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'maybe'},
          'DB_MYSQL_PUBLIC_KEY_RETRIEVAL',
        ),
      ]) {
        expect(
          check({'DB_CONNECTION': driver, ...env}).single,
          isA<ConfigIssue>()
              .having((i) => i.level, 'level', ConfigIssueLevel.error)
              .having((i) => i.message, 'message', contains(says)),
          reason: '$driver $env',
        );
      }
      expect(
        check({
          'DB_CONNECTION': driver,
          'DB_MYSQL_SERVER_PUBLIC_KEY': good,
          'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'false',
        }),
        isEmpty,
      );
    }
    expect(
      check({'DB_CONNECTION': 'pgsql', 'DB_MYSQL_SERVER_PUBLIC_KEY': bad}),
      isEmpty,
      reason: 'only MySQL and MariaDB read it',
    );
  });
}
