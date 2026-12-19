// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_extra_auth_data_response.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../mysql_protocol.dart';
import '../../utils/byte_data_writer.dart';

/// Representa o pacote de resposta com dados extras de autenticação.
///
/// Esse pacote é utilizado durante a autenticação, especialmente com plugins
/// que requerem dados adicionais (extra auth data) do cliente. O pacote inclui:
/// - Os dados de autenticação extras.
/// - Um byte nulo final (0x00) para finalizar o pacote.
class MySQLPacketExtraAuthDataResponse extends MySQLPacketPayload {
  /// Dados extras de autenticação a serem enviados para o servidor.
  final Uint8List data;
  final bool appendNullTerminator;

  /// Construtor para criar uma instância de [MySQLPacketExtraAuthDataResponse].
  MySQLPacketExtraAuthDataResponse({
    required this.data,
    this.appendNullTerminator = true,
  });

  /// Codifica o pacote em um [Uint8List] para envio ao servidor.
  ///
  /// A codificação consiste em:
  /// 1. Escrever os dados extras de autenticação.
  /// 2. Escrever um byte nulo (0x00) para finalizar o pacote.
  @override
  Uint8List encode() {
    final buffer = ByteDataWriter(endian: Endian.little);
    buffer.write(data);
    if (appendNullTerminator) {
      buffer.writeUint8(0);
    }
    return buffer.toBytes();
  }
}
