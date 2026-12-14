// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_empty_payload.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';
import '../../../mysql_protocol.dart';

/// Representa um payload vazio para pacotes MySQL.
///
/// Essa classe é utilizada quando o pacote MySQL não contém nenhum dado adicional
/// além do cabeçalho. Por exemplo, alguns pacotes de resposta (como OK ou EOF) podem
/// não precisar enviar informações no payload. O método [encode] não está implementado,
/// pois esse payload não deve ser enviado ao servidor.
class MySQLPacketEmptyPayload extends MySQLPacketPayload {
  @override
  Uint8List encode() {
    throw UnimplementedError(
        "Encode não implementado para MySQLPacketEmptyPayload");
  }
}
