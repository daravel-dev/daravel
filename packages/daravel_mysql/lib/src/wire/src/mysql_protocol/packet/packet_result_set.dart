// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_result_set.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../mysql_protocol.dart';

/// Representa um result set retornado pelo servidor MySQL.
///
/// Esse pacote encapsula todas as informações de um result set que foi recebido
/// após a execução de uma consulta. Ele inclui:
/// - [columnCount]: Número de colunas presentes no result set.
/// - [columns]: Lista de definições de coluna ([MySQLColumnDefinitionPacket]),
///   que descrevem os metadados de cada coluna (nome, tipo, charset, etc.).
/// - [rows]: Lista de linhas do result set, onde cada linha é um
///   [MySQLResultSetRowPacket] contendo os valores decodificados de cada coluna.
class MySQLPacketResultSet extends MySQLPacketPayload {
  /// Número de colunas no result set.
  final BigInt columnCount;

  /// Lista de definições das colunas.
  final List<MySQLColumnDefinitionPacket> columns;

  /// Lista de linhas do result set.
  final List<MySQLResultSetRowPacket> rows;

  /// Construtor da classe.
  MySQLPacketResultSet({
    required this.columnCount,
    required this.columns,
    required this.rows,
  });

  /// O método [encode] não está implementado, pois este pacote geralmente é utilizado
  /// para decodificação dos dados enviados pelo servidor.
  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode não implementado para MySQLPacketResultSet");
  }
}
