// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// test/test_config.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:io';

import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

// Daravel: the server is the one of daravel_mysql's integration tests.
// DARAVEL_TEST_MYSQL_TLS with its CA in DARAVEL_TEST_MYSQL_TLS_CA (both set,
// as in CI) runs the suite over TLS with the certificate verified, as
// upstream's CI does; otherwise DARAVEL_TEST_MYSQL, without TLS
// (MYSQL_SECURE=true turns TLS on there). Without TLS, MySQL 8's
// caching_sha2_password accepts the tests' connections only once the
// server has cached the user's password hash, which takes one full
// authentication: skipWithoutServer() has each file open one connection
// with allowPublicKeyRetrieval first (_warmAuthCache). Without either
// variable, the tests that need a server are skipped (skipWithoutServer).
String? _env(String name) {
  final value = Platform.environment[name];
  return value == null || value.isEmpty ? null : value;
}

final String? _tlsCa = _env('DARAVEL_TEST_MYSQL_TLS_CA');

final bool _overTls = _env('DARAVEL_TEST_MYSQL_TLS') != null && _tlsCa != null;

final Uri? _server = () {
  final url =
      _overTls ? _env('DARAVEL_TEST_MYSQL_TLS') : _env('DARAVEL_TEST_MYSQL');
  return url == null ? null : Uri.parse(url);
}();

List<String> get _userInfo => (_server?.userInfo ?? '').split(':');

/// Registers one skipped test and returns true when no server is set, so a
/// file's main() can return before it registers tests that need one.
/// Without TLS it registers [_warmAuthCache] as the file's first setUpAll.
bool skipWithoutServer() {
  if (_server != null) {
    if (!mysqlTestSecure) setUpAll(_warmAuthCache);
    return false;
  }
  test('needs a MySQL or MariaDB server (DARAVEL_TEST_MYSQL not set)', () {},
      skip: true);
  return true;
}

/// One full caching_sha2_password authentication without TLS (the server's
/// RSA key fetched and the password sent encrypted with it), after which
/// the server has the user's hash cached and accepts the fast path the
/// tests' connections use. A fresh server, or FLUSH PRIVILEGES, has none.
Future<void> _warmAuthCache() async {
  final connection = await MySQLConnection.createConnection(
    host: mysqlTestHost,
    port: mysqlTestPort,
    userName: mysqlTestUser,
    password: mysqlTestPassword,
    databaseName: mysqlTestDatabase,
    secure: false,
    allowPublicKeyRetrieval: true,
  );
  await connection.connect();
  await connection.close();
}

String get mysqlTestHost => _server?.host ?? 'localhost';

int get mysqlTestPort =>
    _server != null && _server!.hasPort ? _server!.port : 3306;

String get mysqlTestUser => Uri.decodeComponent(_userInfo.first);

String get mysqlTestPassword =>
    _userInfo.length > 1 ? Uri.decodeComponent(_userInfo[1]) : '';

String get mysqlTestDatabase => _server?.path.replaceFirst('/', '') ?? '';

bool _testCaLoaded = false;

/// With TLS the server certificate is verified, so the suite trusts the CA
/// in DARAVEL_TEST_MYSQL_TLS_CA (the one that signed the test server's
/// certificate).
bool get mysqlTestSecure {
  final secure =
      _parseBool(Platform.environment['MYSQL_SECURE'], defaultValue: _overTls);
  if (secure && !_testCaLoaded) {
    _testCaLoaded = true;
    final ca = mysqlTestCaCert;
    if (ca != null && ca.isNotEmpty) {
      SecurityContext.defaultContext.setTrustedCertificates(ca);
    }
  }
  return secure;
}

String? get mysqlTestCaCert => _overTls ? _tlsCa : null;

String? get mysqlRestartCommand =>
    Platform.environment['MYSQL_RESTART_COMMAND'];

/// MySQL has a JSON type from 5.7 on; MariaDB maps JSON to LONGTEXT.
Future<bool> serverHasJsonType(MySQLConnection conn) =>
    _mysqlAtLeast(conn, [5, 7]);

/// DATETIME(6) and TIME(6) keep fractions of a second from MySQL 5.6.4 on.
Future<bool> serverHasFractionalSeconds(MySQLConnection conn) =>
    _mysqlAtLeast(conn, [5, 6, 4]);

/// True on MariaDB (10+ has both features) or MySQL [minimum] and later.
Future<bool> _mysqlAtLeast(MySQLConnection conn, List<int> minimum) async {
  final result = await conn.execute('SELECT VERSION() AS v');
  final version = result.rows.first.colByName('v')! as String;
  if (version.contains('MariaDB')) return true;
  final parts = version
      .split(RegExp(r'[.-]'))
      .take(minimum.length)
      .map(int.parse)
      .toList();
  for (var i = 0; i < minimum.length; i++) {
    if (parts[i] != minimum[i]) return parts[i] > minimum[i];
  }
  return true;
}

bool _parseBool(String? value, {required bool defaultValue}) {
  if (value == null || value.isEmpty) {
    return defaultValue;
  }

  switch (value.toLowerCase()) {
    case '1':
    case 'true':
    case 'yes':
    case 'y':
    case 'on':
      return true;
    case '0':
    case 'false':
    case 'no':
    case 'n':
    case 'off':
      return false;
    default:
      return defaultValue;
  }
}
