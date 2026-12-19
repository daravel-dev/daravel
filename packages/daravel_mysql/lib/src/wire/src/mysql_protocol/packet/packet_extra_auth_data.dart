// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_extra_auth_data.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../exception.dart';
import '../../../mysql_protocol.dart';

/// Representa o pacote de dados extras de autenticação enviado pelo servidor.
///
/// Esse pacote é utilizado durante o processo de autenticação quando o
/// servidor precisa enviar dados adicionais para o cliente (por exemplo,
/// no contexto do plugin de autenticação caching_sha2_password).
///
/// O pacote possui a seguinte estrutura:
/// 1. Um byte de header.
/// 2. Dados do plugin (pluginData) no restante do buffer.
class MySQLPacketExtraAuthData extends MySQLPacketPayload {
  /// Header do pacote (1 byte).
  final int header;

  /// Dados do plugin de autenticação enviados pelo servidor.
  final Uint8List pluginData;

  /// Construtor para criar uma instância de [MySQLPacketExtraAuthData].
  MySQLPacketExtraAuthData({
    required this.header,
    required this.pluginData,
  });

  /// Decodifica um buffer [Uint8List] recebido do servidor e retorna uma instância
  /// de [MySQLPacketExtraAuthData].
  ///
  /// O buffer é interpretado da seguinte forma:
  /// 1. O primeiro byte é lido como o header.
  /// 2. O restante do buffer é lido como uma string UTF-8, que representa os dados do plugin.
  factory MySQLPacketExtraAuthData.decode(Uint8List buffer) {
    if (buffer.isEmpty) {
      throw const MySQLProtocolException(
        'Truncated MySQLPacketExtraAuthData: empty buffer',
      );
    }
    final byteData = ByteData.sublistView(buffer);
    int offset = 0;

    // Leitura do header (1 byte; AuthMoreData header is 0x01)
    final header = byteData.getUint8(offset);
    if (header != 0x01) {
      throw MySQLProtocolException(
        'Invalid MySQLPacketExtraAuthData header: '
        'expected 0x01, got 0x${header.toRadixString(16)}',
      );
    }
    offset += 1;

    final pluginData = Uint8List.sublistView(buffer, offset);

    return MySQLPacketExtraAuthData(
      header: header,
      pluginData: pluginData,
    );
  }

  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode não implementado para MySQLPacketExtraAuthData");
  }
}
