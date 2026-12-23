// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_column_count.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';

import '../../../exception.dart';
import '../../../mysql_protocol.dart';
import '../../../mysql_protocol_extension.dart';

/// Representa o pacote "Column Count" do protocolo MySQL.
///
/// Esse pacote é enviado pelo servidor para indicar o número de colunas que serão retornadas
/// em um result set. O número de colunas é codificado como um inteiro com codificação length-encoded.
///
/// Essa classe é utilizada durante a leitura inicial de um result set para determinar quantas
/// colunas serão processadas posteriormente.
class MySQLPacketColumnCount extends MySQLPacketPayload {
  /// More than any server has (4096 columns a table, and COM_STMT_PREPARE
  /// counts them in two bytes): a broken server that announces more would
  /// have the client collect definitions without end.
  static final BigInt _maxColumns = BigInt.from(0xffff);

  /// Número de colunas presentes no result set.
  final BigInt columnCount;

  /// Construtor da classe.
  MySQLPacketColumnCount({
    required this.columnCount,
  });

  /// Decodifica um buffer [Uint8List] recebido do servidor e cria uma instância de
  /// [MySQLPacketColumnCount].
  ///
  /// O buffer contém o número de colunas codificado como um inteiro com codificação length-encoded.
  /// A função [getVariableEncInt] é utilizada para extrair esse valor a partir do início do buffer.
  factory MySQLPacketColumnCount.decode(Uint8List buffer) {
    final columnCount = buffer.getVariableEncIntAt(0);
    if (columnCount.$1 < BigInt.one) {
      throw MySQLProtocolException(
        'Invalid column count in MySQLPacketColumnCount: ${columnCount.$1}',
      );
    }
    if (columnCount.$1 > _maxColumns) {
      throw MySQLProtocolException(
        'Too many columns in MySQLPacketColumnCount: ${columnCount.$1}',
      );
    }

    return MySQLPacketColumnCount(
      columnCount: columnCount.$1,
    );
  }

  /// Método de codificação não implementado.
  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode não implementado para MySQLPacketColumnCount");
  }
}
