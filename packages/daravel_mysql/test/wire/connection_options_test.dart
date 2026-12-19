// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// test/connection_options_test.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

void main() {
  test('createConnection rejects invalid auto-prepared cache capacity',
      () async {
    await expectLater(
      MySQLConnection.createConnection(
        host: '127.0.0.1',
        port: 3306,
        userName: 'dart',
        password: 'dart',
        autoPreparedStatementCacheCapacity: 0,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('pool rejects invalid auto-prepared cache capacity', () {
    expect(
      () => MySQLConnectionPool(
        host: '127.0.0.1',
        port: 3306,
        userName: 'dart',
        password: 'dart',
        maxConnections: 1,
        autoPreparedStatementCacheCapacity: 0,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('pool still rejects pooled streaming shortcut', () async {
    final pool = MySQLConnectionPool(
      host: '127.0.0.1',
      port: 3306,
      userName: 'dart',
      password: 'dart',
      maxConnections: 1,
    );

    await expectLater(
      pool.execute('SELECT 1', null, true),
      throwsA(isA<MySQLClientException>()),
    );
  });
}
