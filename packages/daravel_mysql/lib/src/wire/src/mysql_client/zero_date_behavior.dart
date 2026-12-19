// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_client/zero_date_behavior.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import '../../exception.dart';

/// What the typed reads (`typedAssoc()`, `typedColAt<DateTime>()`,
/// `typedColByName<DateTime>()`) return for a DATE, DATETIME or TIMESTAMP
/// value [DateTime] cannot represent: the zero date `0000-00-00`, a zero
/// month or day (`2024-05-00`) or an invalid date stored under
/// ALLOW_INVALID_DATES (`2024-02-30`). `colAt()` and `assoc()` always return
/// the server's text.
///
/// The same choice as Connector/J's `zeroDateTimeBehavior`.
enum ZeroDateBehavior {
  /// The value is `null`, as for SQL NULL.
  convertToNull,

  /// A [MySQLClientException] naming the value is thrown.
  exception,
}
