// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_binary_result_set_row.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../mysql_protocol.dart';
import '../../../exception.dart';
import '../row_reader.dart';

/// Representa um pacote de linha de result set no modo binário.
///
/// Esse pacote é utilizado quando o servidor envia um result set em formato
/// binário (por exemplo, para prepared statements). Ele contém os valores de cada
/// coluna, decodificados conforme os tipos definidos em [colDefs].
///
/// O pacote possui o seguinte formato:
/// - 1 byte de header (deve ser 0x00).
/// - Um bitmap de nulos que indica quais colunas possuem valor nulo.
/// - Os dados binários de cada coluna, conforme o tipo definido.
class MySQLBinaryResultSetRowPacket extends MySQLPacketPayload {
  /// Lista dos valores decodificados para cada coluna.
  /// Pode conter [Uint8List] para colunas binárias ou outros tipos (ex.: [String], [int], etc.).
  final List<dynamic> values;

  MySQLBinaryResultSetRowPacket({
    required this.values,
  });

  /// Decodifica um pacote de linha de result set no modo binário.
  ///
  /// [buffer] é o pacote recebido do servidor.
  /// [colDefs] é a lista de definições de coluna que contém os tipos de cada coluna.
  ///
  /// Retorna uma instância de [MySQLBinaryResultSetRowPacket] com os valores decodificados.
  ///
  /// Lança [MySQLProtocolException] se o header do pacote não for 0x00.
  factory MySQLBinaryResultSetRowPacket.decode(
      Uint8List buffer, List<MySQLColumnDefinitionPacket> colDefs,
      {List<bool>? textualColumns}) {
    if (buffer.isEmpty) {
      throw const MySQLProtocolException(
        'Cannot decode MySQLBinaryResultSetRowPacket: empty packet buffer',
      );
    }

    final values =
        readBinaryRow(buffer, 0, buffer.length, colDefs, textualColumns);
    return MySQLBinaryResultSetRowPacket(
      values: values,
    );
  }

  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode not implemented for MySQLBinaryResultSetRowPacket");
  }
}
