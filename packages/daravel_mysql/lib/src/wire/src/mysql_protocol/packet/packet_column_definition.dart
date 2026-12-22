// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_column_definition.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../exception.dart';
import '../../../mysql_protocol.dart';
import '../../../mysql_protocol_extension.dart';
import '../row_reader.dart';

/// Representa um pacote de definição de coluna (Column Definition Packet)
/// no protocolo MySQL.
///
/// Esse pacote contém informações sobre uma coluna retornada em um result set,
/// tais como o catálogo, esquema, nome da tabela, nome da coluna, charset,
/// tamanho da coluna, tipo de dados, flags e número de decimais.
class MySQLColumnDefinitionPacket extends MySQLPacketPayload {
  /// Nome do catálogo da coluna.
  final String catalog;

  /// Nome do esquema (database) da coluna.
  final String schema;

  /// Nome da tabela (alias/`AS`).
  final String table;

  /// Nome original da tabela.
  final String orgTable;

  /// Nome da coluna (alias/`AS`).
  final String name;

  /// Nome original da coluna.
  final String orgName;

  /// Charset utilizado na coluna (collation).
  final int charset;

  /// Tamanho (máximo) da coluna em bytes ou caracteres, dependendo do tipo.
  final int columnLength;

  /// Tipo de dado da coluna (ex.: 0xfd = varString, 0xfc = blob, etc.).
  final MySQLColumnType type;

  /// Flags da coluna (por exemplo, se é unsigned, binária, etc.).
  final int flags;

  /// Número de decimais (para colunas numéricas).
  final int decimals;

  /// Construtor do pacote de definição de coluna.
  MySQLColumnDefinitionPacket({
    required this.catalog,
    required this.schema,
    required this.table,
    required this.orgTable,
    required this.name,
    required this.orgName,
    required this.charset,
    required this.columnLength,
    required this.type,
    required this.flags,
    required this.decimals,
  });

  /// Decodifica um [Uint8List] recebido do servidor MySQL e constrói
  /// um objeto [MySQLColumnDefinitionPacket].
  ///
  /// A sequência de leitura segue a especificação do protocolo MySQL:
  ///
  /// 1. `catalog` (length-encoded string)
  /// 2. `schema` (length-encoded string)
  /// 3. `table` (length-encoded string)
  /// 4. `org_table` (length-encoded string)
  /// 5. `name` (length-encoded string)
  /// 6. `org_name` (length-encoded string)
  /// 7. `lengthOfFixedLengthFields` (length-encoded integer; geralmente 0x0c)
  /// 8. `charset` (2 bytes, little-endian)
  /// 9. `column_length` (4 bytes, little-endian)
  /// 10. `type` (1 byte)
  /// 11. `flags` (2 bytes, little-endian)
  /// 12. `decimals` (1 byte)
  /// 13. `filler` (2 bytes, geralmente 0x00 0x00)
  ///
  /// Ao final, retorna uma instância de [MySQLColumnDefinitionPacket].
  factory MySQLColumnDefinitionPacket.decode(Uint8List buffer) {
    final byteData = ByteData.sublistView(buffer);

    // 1-6) catalog, schema, table, org_table, name, org_name
    // (length-encoded strings)
    final texts = readTexts(buffer, 0, 6);
    var offset = texts.$2;

    // 7) Lê lengthOfFixedLengthFields (geralmente 0x0c)
    final lengthOfFixedLengthFields = buffer.getVariableEncIntAt(offset);
    if (lengthOfFixedLengthFields.$1 < BigInt.from(0x0c)) {
      throw MySQLProtocolException(
        'Invalid fixed-fields length in MySQLColumnDefinitionPacket: '
        '${lengthOfFixedLengthFields.$1}',
      );
    }
    offset += lengthOfFixedLengthFields.$2;

    if (BigInt.from(buffer.length - offset) < lengthOfFixedLengthFields.$1) {
      throw MySQLProtocolException(
        'Truncated fixed-length fields in MySQLColumnDefinitionPacket: '
        'declared ${lengthOfFixedLengthFields.$1} bytes, '
        'available ${buffer.length - offset}',
      );
    }

    // 8) Lê charset (2 bytes, little-endian)
    final charset = byteData.getUint16(offset, Endian.little);
    offset += 2;

    // 9) Lê column_length (4 bytes, little-endian)
    final columnLength = byteData.getUint32(offset, Endian.little);
    offset += 4;

    // 10) Lê type (1 byte)
    final colType = byteData.getUint8(offset);
    offset += 1;

    // 11) Lê flags (2 bytes, little-endian)
    final flags = byteData.getUint16(offset, Endian.little);
    offset += 2;

    // 12) Lê o número de decimais (1 byte)
    final decimals = byteData.getUint8(offset);
    offset += 1;

    // 13) Pula 2 bytes de filler (geralmente 0x00 0x00)
    offset += 2;

    // Retorna a instância
    return MySQLColumnDefinitionPacket(
      catalog: texts.$1[0],
      schema: texts.$1[1],
      table: texts.$1[2],
      orgTable: texts.$1[3],
      name: texts.$1[4],
      orgName: texts.$1[5],
      charset: charset,
      columnLength: columnLength,
      type: MySQLColumnType.create(colType),
      flags: flags,
      decimals: decimals,
    );
  }

  @override
  Uint8List encode() {
    // Esse pacote raramente precisa ser reconstruído e enviado para o servidor,
    // pois é uma mensagem retornada pelo servidor ao cliente. Em geral, não é necessário
    // implementar a codificação ("encode").
    throw UnimplementedError(
      "Encode não implementado para MySQLColumnDefinitionPacket",
    );
  }
}
