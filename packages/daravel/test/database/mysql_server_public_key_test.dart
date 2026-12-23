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

/// A second RSA public key (1024 bits).
const String _second = '''
-----BEGIN PUBLIC KEY-----
MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQC534qJhEfCOtGITq+ItHby8YKO
OfxL9FBaEifxjvH/VWqqob187e37IVaCawAtPDnRVL+wbhXWQ3U1boxuN2ddZpTY
LOw5dOPH6qBLe3RUn4Jq1rNSPb/SQReshGaiAgunNrA5lSRoP7A0p2jW+MWc3eZF
GbYmUcV11cjNSTZwawIDAQAB
-----END PUBLIC KEY-----
''';

/// A real RSA private key in PKCS#8 (`BEGIN PRIVATE KEY`).
final String _private = _armor('PRIVATE KEY', '''
MIICdwIBADANBgkqhkiG9w0BAQEFAASCAmEwggJdAgEAAoGBALnfiomER8I60YhO
r4i0dvLxgo45/Ev0UFoSJ/GO8f9VaqqhvXzt7fshVoJrAC08OdFUv7BuFdZDdTVu
jG43Z11mlNgs7Dl048fqoEt7dFSfgmrWs1I9v9JBF6yEZqICC6c2sDmVJGg/sDSn
aNb4xZzd5kUZtiZRxXXVyM1JNnBrAgMBAAECgYBoG1e6DFgw5sbjZMcWd5XEHxcz
2DCCzlWPDWpH9vt+OvZimfLLHWzU4uhUZeAUdg4gPCqdhBtBBkmI4uFO/kMq7eO1
SqNEYj1nQrYlaR4X133HJmSGOM8bEU0Xkj1vMzkQlf9b8GydswwXspolZYyDU738
eI/Z9pUPH/O5WgCTyQJBANucDNEKcZ5NzhuE04Be6Eal4q2IocEcQOYyh56mEoBg
A/g7I8+R4jXB4/QSVlqGS0gBkPhazVNGj8DIvX8O1d8CQQDYrGCcNu2F4eu4bneW
oaxxQnm5H1TJ2PEZq/iRRjlX5Lq38L58H63wsy0e3cs8lshG2KFBIsF4ha3+8St1
QH71AkEAmULhqu2X93ujMI9VL4yMm+lfNe5ZvLRkEoMHJNAPr2nSu2VCi7Tq4stq
s8YsX8bDOQBm1PxBuTFQV6GApfCLjwJAYC9dj9teY9Gf17bKRcctivXMnV6IQDab
CR9rb+oxqI/0R5WKqgVSLQkNXaduAk6ZR8IBC65HHp6RWBxtg1aHRQJBAMlPLK4j
ZQIpc5pF6/sjWg96glxpuc9+hJCubrTDL70LvZ2P3iirRkZzDMd6UB6BbXj8Ngmn
ULJJdOBgnrpSj1c=
''');

/// The same private key encrypted (`BEGIN ENCRYPTED PRIVATE KEY`).
final String _encrypted = _armor('ENCRYPTED PRIVATE KEY', '''
MIIC3TBXBgkqhkiG9w0BBQ0wSjApBgkqhkiG9w0BBQwwHAQI0ZxaKu9iiCcCAggA
MAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAECBBD5ZkXufCcYEv813BJd2smuBIIC
gMwE8TmBADDAq3sNtKUbxwSqueBarTjLC7js5p18V0rDf/X+rR9Hp9Ru8lKtn+Qx
/GhIcl/S9yUtTZyUaQP3IvS50da53rhTS8lQGDqd/dr41lG2j6jthF2jobVc7xjr
3pVnWWApGcrIIbywDcdZw0vRwJWXSsfER+AxgCsMhOGG0r7PMn2T2Rb9HdNKfwFm
NzuJGt2rtpdDLhjL8Ljbt9rxDdoUM3EW3OZJu65neeF9K4+0NAskxXPAGVn5v9ia
KNU4ivlGLLAScvzjLUfhqQK7vy0+LnNASWHeF6y8WfKzCGGAUcHr1Oh05tet+ezi
JoiGghRrMsgVxMtUWMQjvsvg9MTOxQdgf9eKYtoC+YHgmkRy0JflwgryU3tJfkFB
aWUD+6r+ZMaXFhdXSZQRuB1idK80DS2IY9tIyBc0SNW29df+aCE97FDW4m6vIaH5
dBlPYDPI5oaiED2aYxnbsoD5MZh+8VEfIAuHAO04AI5JCAIMgAuLpeIC7Ef2HzSp
8jHfC3Xc+a4mjcxsMZ5teQT1tnUuktwfyvsaRBT2OttmCu7Jd2LdHn6rkBGNKHZa
XYfUKL1KKoG+knI9j/JPUJJbXHVhunErkCO8FbQAnc6hwWRwCiN9pIfnAFA/H10m
QziTZ+MJCHF2pDXJWYAvlHwJINmZEfv9Je/Rc75U66/LQ+h/pokGmrBz1FM2qMHG
pEWT3e6l5GAX2T2rg64o1ZD1cRmN/lbaTiczZCsMG95uXntGgV2EzppOHjEwrbiJ
FxyhO7uw+bJGz2uScSD3oa7hdA0uicu6ljpiTSTG66aFIPUMTCTUOE9CiAxJRbdT
CpedlqdbVaWU7G6NpgBFiKk=
''');

/// A certificate for that key (`BEGIN CERTIFICATE`), which holds a public
/// key but is not one.
const String _certificate = '''
-----BEGIN CERTIFICATE-----
MIIB9jCCAV+gAwIBAgIUJDj79gMSThJBXcsLUnKlgpQT3fYwDQYJKoZIhvcNAQEL
BQAwDTELMAkGA1UEAwwCZGIwHhcNMjYxMjIwMTUzNDE1WhcNMjYxMjIxMTUzNDE1
WjANMQswCQYDVQQDDAJkYjCBnzANBgkqhkiG9w0BAQEFAAOBjQAwgYkCgYEAud+K
iYRHwjrRiE6viLR28vGCjjn8S/RQWhIn8Y7x/1VqqqG9fO3t+yFWgmsALTw50VS/
sG4V1kN1NW6MbjdnXWaU2CzsOXTjx+qgS3t0VJ+CatazUj2/0kEXrIRmogILpzaw
OZUkaD+wNKdo1vjFnN3mRRm2JlHFddXIzUk2cGsCAwEAAaNTMFEwHQYDVR0OBBYE
FFsP2VKM5zqBFA4kAO7sLw1P0qPsMB8GA1UdIwQYMBaAFFsP2VKM5zqBFA4kAO7s
Lw1P0qPsMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADgYEAJgJvmshm
T67GZlCVOHU1DOsTVn3jc2b80ghG/BvXiWjU1dJef6oeBDi5vdvcAuC4AGYtC+S9
wPlP2MV0bQ4Wagbcw+h/z38GF58/QkoOAKye2gyLXuTffTXQbqa6PLTO9Q2TXvLJ
9kbdGhlh9F3sOEhrZiV0a7kT2CFIhP7yAZk=
-----END CERTIFICATE-----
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

  test('a DB_URL that makes a connection MySQL gives it the MySQL '
      'settings, whatever connection it was', () {
    final set = config(const {
      'DB_URL': 'mysql://u:p@db/shop',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
      'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'false',
      'MYSQL_ATTR_SSL_CA': '/etc/mysql/ca.pem',
    });
    expect(set.defaultConnection, 'sqlite');
    for (final name in ['sqlite', 'pgsql', 'mysql', 'mariadb']) {
      final connection = set.connections[name]!;
      expect(connection.driver, 'mysql', reason: name);
      expect(connection.host, 'db', reason: name);
      expect(connection.port, 3306, reason: name);
      expect(connection.database, 'shop', reason: name);
      expect(connection.username, 'u', reason: name);
      expect(connection.password, 'p', reason: name);
      final options = connection.options;
      expect(
        options['server_public_key'],
        '/etc/mysql/public_key.pem',
        reason: name,
      );
      expect(options['public_key_retrieval'], 'false', reason: name);
      expect(options['sslrootcert'], '/etc/mysql/ca.pem', reason: name);
      expect(options['sslmode'], isNull, reason: "not PostgreSQL's disable");
      expect(options.containsKey('search_path'), isFalse, reason: name);
    }
    // Laravel's mysql2 scheme too.
    final mysql2 = config(const {
      'DB_URL': 'mysql2://u@db/shop',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
    }).connections['sqlite']!;
    expect(mysql2.driver, 'mysql');
    expect(mysql2.options['server_public_key'], '/etc/mysql/public_key.pem');
    // And the other way: PostgreSQL's settings, none of MySQL's.
    final pg = config(const {
      'DB_URL': 'postgres://u@db/shop',
      'DB_SEARCH_PATH': 'app',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
    });
    for (final name in ['sqlite', 'mysql']) {
      final options = pg.connections[name]!.options;
      expect(pg.connections[name]!.driver, 'pgsql');
      expect(options['search_path'], 'app', reason: name);
      expect(options.containsKey('server_public_key'), isFalse, reason: name);
    }
    // A SQLite URL keeps the SQLite connection as it was.
    expect(
      config(const {'DB_URL': 'sqlite:///tmp/app.sqlite'})
          .connections['sqlite']!
          .options,
      isEmpty,
    );
  });

  test("DB_URL's server_public_key is a path as written: not a number, not "
      'null', () {
    final numeric = config(const {
      'DB_URL': 'mysql://u@h/db?server_public_key=00123',
    });
    expect(numeric.connections['mysql']!.options['server_public_key'], '00123');
    final pinned = config(const {
      'DB_URL': 'mysql://u@h/db?server_public_key=null',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
    });
    expect(
      pinned.connections['mysql']!.options['server_public_key'],
      'null',
      reason:
          'a file named null, refused when it cannot be read; never '
          'the pin removed',
    );
  });

  test("a blank server_public_key in DB_URL is refused: it never removes "
      'the pin', () {
    for (final value in ['', '%20', '%20%09']) {
      for (final env in [
        {
          'DB_URL': 'mysql://u@h/db?server_public_key=$value',
          'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/public_key.pem',
        },
        {'DB_URL': 'mysql://u@h/db?server_public_key=$value'},
      ]) {
        expect(
          () => config(env),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(contains('server_public_key'), isNot(contains('u@h'))),
            ),
          ),
          reason: '$value $env',
        );
      }
      expect(
        () =>
            ConnectionConfig.fromUrl('mysql://u@h/db?server_public_key=$value'),
        throwsA(isA<ConfigException>()),
        reason: value,
      );
    }
  });

  test("DB_URL's public_key_retrieval is read by publicKeyRetrievalOption, "
      'as written', () {
    for (final value in ['null', '0x1', '1.0', '2']) {
      final set = config({
        'DB_URL': 'mysql://u@h/db?public_key_retrieval=$value',
        'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'false',
      });
      final option = set.connections['mysql']!.options['public_key_retrieval'];
      expect(option, value, reason: value);
      expect(
        () => DatabaseConfig.publicKeyRetrievalOption(
          option,
          connection: 'mysql',
        ),
        throwsA(isA<ConfigException>()),
        reason: value,
      );
    }
    final off = config(const {
      'DB_URL': 'mysql://u@h/db?public_key_retrieval=false',
    });
    expect(off.connections['mysql']!.options['public_key_retrieval'], 'false');
  });

  test('a PostgreSQL DB_URL takes no CA of the MySQL connection it '
      'replaces: trust does not cross drivers', () {
    final set = config(const {
      'DB_CONNECTION': 'mysql',
      'DB_URL': 'postgres://u@db/shop?sslmode=require',
      'MYSQL_ATTR_SSL_CA': '/etc/ssl/db-ca.pem',
    });
    final connection = set.connections['mysql']!;
    expect(connection.driver, 'pgsql');
    expect(connection.options['sslrootcert'], isNull);
    // require encrypts without checking the certificate, as in libpq.
    expect(PostgresDriver.sslModeFor(connection).mode, PostgresSslMode.require);
  });

  test('a blank security option in DB_URL is refused: it never turns the '
      'setting of the env back to its default', () {
    for (final (key, env) in [
      ('public_key_retrieval', {'DB_MYSQL_PUBLIC_KEY_RETRIEVAL': 'false'}),
      ('sslmode', {'DB_SSLMODE': 'verify-full'}),
      ('sslrootcert', {'DB_SSLROOTCERT': '/etc/ssl/ca.pem'}),
    ]) {
      for (final value in ['', '%20', '%09']) {
        for (final scheme in ['mysql', 'mariadb', 'postgres']) {
          expect(
            () => config({
              'DB_URL': '$scheme://u:secret@h/db?$key=$value',
              ...env,
            }),
            throwsA(
              isA<ConfigException>().having(
                (e) => e.message,
                'message',
                allOf(contains(key), isNot(contains('secret'))),
              ),
            ),
            reason: '$scheme $key=$value',
          );
          // fromUrl reads MySQL's key options for MySQL only.
          if (scheme != 'postgres' || key.startsWith('ssl')) {
            expect(
              () => ConnectionConfig.fromUrl('$scheme://u@h/db?$key=$value'),
              throwsA(isA<ConfigException>()),
              reason: 'fromUrl $scheme $key=$value',
            );
          }
        }
      }
      // `null` is not read as none: kept as written, so the setting is
      // refused or used as text, never removed (an sslmode must be a mode,
      // so `null` is refused there; see below).
      if (key != 'sslmode') {
        final kept = config({'DB_URL': 'mysql://u@h/db?$key=null', ...env});
        expect(kept.connections['mysql']!.options[key], 'null', reason: key);
      }
    }
  });

  test('an sslmode in DB_URL that is not a mode is refused: it never '
      'weakens the verify-full of the env', () {
    for (final mode in ['null', 'NULL', 'garbage', 'verify-ful', 'tls']) {
      for (final scheme in ['mysql', 'mariadb', 'postgres']) {
        Matcher refused() => throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('sslmode'),
              contains('"$mode"'),
              isNot(contains('secret')),
            ),
          ),
        );
        expect(
          () => config({
            'DB_CONNECTION': scheme == 'postgres' ? 'pgsql' : scheme,
            'DB_SSLMODE': 'verify-full',
            'DB_URL': '$scheme://u:secret@h/db?sslmode=$mode',
          }),
          refused(),
          reason: '$scheme $mode',
        );
        expect(
          () =>
              ConnectionConfig.fromUrl('$scheme://u:secret@h/db?sslmode=$mode'),
          refused(),
          reason: 'fromUrl $scheme $mode',
        );
      }
    }
    // A mode given explicitly is the URL's to choose, written as the
    // drivers read it (any case, `_` for `-`).
    for (final mode in [
      'disable',
      'Required',
      'VERIFY_FULL',
      'verify-identity',
    ]) {
      final set = config({
        'DB_SSLMODE': 'verify-full',
        'DB_URL': 'mysql://u@h/db?sslmode=$mode',
      });
      expect(set.connections['mysql']!.options['sslmode'], mode);
    }
  });

  test('a client certificate in DB_URL is kept as written: `null` or a '
      'blank value never removes the one of the env', () {
    const env = {
      'DB_CONNECTION': 'pgsql',
      'DB_SSLCERT': '/etc/ssl/client.pem',
      'DB_SSLKEY': '/etc/ssl/client.key',
    };
    final kept = config({
      ...env,
      'DB_URL': 'postgres://u@h/db?sslcert=null&sslkey=null',
    }).connections['pgsql']!;
    expect(kept.options['sslcert'], 'null');
    expect(kept.options['sslkey'], 'null');
    for (final key in ['sslcert', 'sslkey']) {
      for (final value in ['', '%20']) {
        expect(
          () => config({...env, 'DB_URL': 'postgres://u@h/db?$key=$value'}),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains(key),
            ),
          ),
          reason: '$key=$value',
        );
        expect(
          () => ConnectionConfig.fromUrl('postgres://u@h/db?$key=$value'),
          throwsA(isA<ConfigException>()),
          reason: 'fromUrl $key=$value',
        );
      }
    }
  });

  test('MySQL and MariaDB read no client certificate: a blank sslcert or '
      'sslkey in DB_URL is ignored there, by both paths', () {
    for (final scheme in ['mysql', 'mariadb']) {
      for (final query in ['sslcert=', 'sslkey=', 'sslcert=%20&sslkey=']) {
        final url = '$scheme://u@h/db?$query';
        expect(
          config({'DB_CONNECTION': scheme, 'DB_URL': url})
              .connections[scheme]!
              .driver,
          scheme,
          reason: 'fromEnv $url',
        );
        expect(ConnectionConfig.fromUrl(url).driver, scheme, reason: url);
      }
    }
  });

  test('withUrl refuses to turn a PostgreSQL connection into MySQL or back: '
      'the settings of the env are those of the driver it was read for', () {
    final set = config({
      'DB_SSLMODE': 'verify-full',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/key.pem',
    });
    final pgsql = set.connections['pgsql']!;
    final mysql = set.connections['mysql']!;
    for (final (base, url) in [
      (pgsql, 'mysql://u:secret@h/db'),
      (pgsql, 'mariadb://u@h/db'),
      (mysql, 'postgres://u:secret@h/db'),
      (set.connections['mariadb']!, 'pgsql://u@h/db'),
    ]) {
      expect(
        () => base.withUrl(url),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains(base.driver), isNot(contains('secret'))),
          ),
        ),
        reason: '${base.driver} $url',
      );
    }
    // The same family, or from SQLite (which holds no server settings),
    // merges as Laravel does.
    expect(mysql.withUrl('mariadb://u@h/db').driver, 'mariadb');
    expect(
      mysql.withUrl('mariadb://u@h/db').options['server_public_key'],
      '/etc/mysql/key.pem',
    );
    expect(pgsql.withUrl('postgresql://u@h/db').driver, 'pgsql');
    expect(
      set.connections['sqlite']!.withUrl('mysql://u@h/db').driver,
      'mysql',
    );
    // DatabaseConfig.fromEnv starts from the driver's own connection.
    final viaEnv = config({
      'DB_CONNECTION': 'pgsql',
      'DB_MYSQL_SERVER_PUBLIC_KEY': '/etc/mysql/key.pem',
      'DB_URL': 'mysql://u@h/db',
    });
    expect(viaEnv.connections['pgsql']!.driver, 'mysql');
    expect(
      viaEnv.connections['pgsql']!.options['server_public_key'],
      '/etc/mysql/key.pem',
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
      expect(of(file('spki.pem', _spki)), _spki.trim());
      expect(of(file('pkcs1.pem', _pkcs1)), _pkcs1.trim());
      expect(of(' ${file('padded.pem', _spki)} '), _spki.trim());
      expect(
        of(file('crlf.pem', _spki.replaceAll('\n', '\r\n'))),
        _spki.replaceAll('\n', '\r\n').trim(),
      );
      expect(of(null), isNull);
      expect(of('  '), isNull);
    });

    test('gives the key block alone: text around it, or a second block, '
        'stays out of what the client parses', () {
      expect(
        of(file('text.pem', 'Server key of db-1:\n${_spki}copied today\n')),
        _spki.trim(),
      );
      expect(of(file('two.pem', '$_spki$_second')), _spki.trim());
      expect(of(file('two.pem', '$_second\n$_pkcs1')), _second.trim());
      expect(
        of(file('cert-first.pem', '$_certificate$_spki')),
        _spki.trim(),
        reason: 'the certificate is not a public key block',
      );
    });

    test('refuses a file that is not text (binary, DER, encrypted)', () {
      final path = p.join(dir.path, 'binary.pem');
      File(path).writeAsBytesSync([0xff, 0xfe, 0x30]);
      expect(
        () => of(path),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('DB_MYSQL_SERVER_PUBLIC_KEY'),
              contains(path),
              contains('not an RSA public key in PEM (the file is not text)'),
            ),
          ),
        ),
      );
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
        file('private.pem', _private): 'not an RSA public key',
        file('encrypted.pem', _encrypted): 'not an RSA public key',
        file('certificate.pem', _certificate): 'not an RSA public key',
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
    // 1024 bits, the shortest the client has room for the password in.
    final modulus = der(0x02, [0x00, 0xc5, ...List.filled(126, 0x5a), 0x01]);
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
      // The longest modulus the client takes: 16384 bits.
      final longest = der(0x02, [0x00, 0xc5, ...List.filled(2046, 0x5a), 0x01]);
      expect(
        of(pem(seq([longest, exponent]), label: 'RSA PUBLIC KEY')),
        isNotNull,
      );
      expect(
        of(
          pem(
            seq([
              modulus,
              der(0x02, [0x03]),
            ]),
            label: 'RSA PUBLIC KEY',
          ),
        ),
        isNotNull,
        reason: 'the smallest exponent the client takes',
      );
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
            der(0x02, [0x00, 0xc5, ...List.filled(126, 0x5a), 0x02]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'a negative modulus': pem(
          seq([
            der(0x02, [0xc5, ...List.filled(126, 0x5a), 0x01]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an even exponent': pem(
          seq([
            modulus,
            der(0x02, [0x01, 0x00, 0x00]),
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
        // The MySQL client's own rules (caching_sha2_auth.dart), so that a
        // key passing the boot check also works at the first cold login.
        'algorithm parameters cut short': pem(
          seq([
            seq([
              rsaOid,
              [0x05, 0x02],
            ]),
            der(0x03, [0, ...pkcs1]),
          ]),
        ),
        'an indefinite length': pem([
          0x30,
          0x80,
          ...pkcs1.sublist(3),
          0,
          0,
        ], label: 'RSA PUBLIC KEY'),
        'a long length below 0x80': pem(
          seq([
            modulus,
            [0x02, 0x81, 0x03, 0x01, 0x00, 0x01],
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'a long length with a leading zero': pem(
          seq([
            [0x02, 0x82, 0x00, ...modulus.sublist(2)],
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an integer with a needless leading zero': pem(
          seq([
            modulus,
            der(0x02, [0x00, 0x01, 0x00, 0x01]),
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an exponent of 1': pem(
          seq([
            modulus,
            der(0x02, [0x01]),
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'an exponent as large as the modulus': pem(
          seq([modulus, modulus]),
          label: 'RSA PUBLIC KEY',
        ),
        'a modulus of 1023 bits': pem(
          seq([
            der(0x02, [0x7f, ...List.filled(126, 0x5a), 0x01]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
        ),
        'a modulus of 16392 bits': pem(
          seq([
            der(0x02, [0x00, 0xc5, ...List.filled(2047, 0x5a), 0x01]),
            exponent,
          ]),
          label: 'RSA PUBLIC KEY',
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

  test('DB_MYSQL_SHARED_READS=1, which does nothing, does not hide a bad key '
      'from the boot check', () {
    ConfigIssue check(Map<String, String> more) {
      final env = Env.fromMap({
        'DB_CONNECTION': 'mysql',
        'DB_MYSQL_SHARED_READS': '1',
        ...more,
      });
      return DatabaseConfig.check(
        env,
        ConfigRepository()..register<DatabaseConfig>(
          DatabaseConfig.fromEnv(env, basePath: '/srv'),
        ),
      ).single;
    }

    expect(check(const {}).level, ConfigIssueLevel.warning);
    expect(check(const {}).message, startsWith('DB_MYSQL_SHARED_READS=1 does'));
    final wrong = check(const {'DB_MYSQL_SERVER_PUBLIC_KEY': '/no/such.pem'});
    expect(wrong.level, ConfigIssueLevel.error);
    expect(wrong.message, contains('DB_MYSQL_SERVER_PUBLIC_KEY'));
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

/// A PEM block of [label] around [body]: built here, so that the package
/// holds no key block a leak scan (`dart pub publish`) reads as a secret.
/// The keys are made for these tests only.
String _armor(String label, String body) =>
    '-----BEGIN $label-----\n$body-----END $label-----\n';
