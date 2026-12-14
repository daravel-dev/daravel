// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_binary_result_set.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../mysql_protocol.dart';

/// Representa um result set binário conforme o protocolo MySQL.
///
/// Esse pacote encapsula os dados de um result set que foi enviado em formato binário,
/// geralmente como resultado da execução de um prepared statement.
///
/// Contém:
/// - [columnCount]: Número de colunas retornadas.
/// - [columns]: Lista de pacotes de definição de coluna ([MySQLColumnDefinitionPacket]) que descrevem cada coluna.
/// - [rows]: Lista de linhas do result set, onde cada linha é um [MySQLBinaryResultSetRowPacket].
class MySQLPacketBinaryResultSet extends MySQLPacketPayload {
  /// Número de colunas no result set.
  final BigInt columnCount;

  /// Lista de definições das colunas.
  final List<MySQLColumnDefinitionPacket> columns;

  /// Lista de linhas do result set.
  final List<MySQLBinaryResultSetRowPacket> rows;

  MySQLPacketBinaryResultSet({
    required this.columnCount,
    required this.columns,
    required this.rows,
  });

  /// Método de codificação não implementado.
  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode não implementado para MySQLPacketBinaryResultSet");
  }
}
