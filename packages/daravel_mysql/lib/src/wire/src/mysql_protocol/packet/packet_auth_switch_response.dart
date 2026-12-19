// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/packet/packet_auth_switch_response.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';
import '../../../mysql_protocol.dart';
import '../../utils/byte_data_writer.dart';

/// Representa o pacote de resposta para o Auth Switch Request.
///
/// Esse pacote é utilizado pelo cliente para enviar a resposta à solicitação
/// de mudança de autenticação enviada pelo servidor. No caso da autenticação
/// nativa (mysql_native_password), a resposta é construída utilizando uma
/// operação XOR entre o SHA1 da senha e o SHA1 da concatenação do desafio
/// enviado pelo servidor com o SHA1 do SHA1 da senha.
class MySQLPacketAuthSwitchResponse extends MySQLPacketPayload {
  /// Dados de autenticação a serem enviados para o servidor.
  final Uint8List authData;

  /// Construtor que recebe os dados de autenticação.
  MySQLPacketAuthSwitchResponse({
    required this.authData,
  });

  /// Cria uma resposta de autenticação para o método nativo utilizando
  /// a senha e o desafio recebido pelo servidor.
  ///
  /// - [password]: A senha do usuário.
  /// - [challenge]: Os dados do desafio enviados pelo servidor (deve ter 20 bytes).
  ///
  /// Se a senha estiver vazia, retorna um pacote com [authData] vazio.
  ///
  /// A resposta é calculada da seguinte forma:
  ///   authData = xor(sha1(password), sha1(challenge + sha1(sha1(password))))
  factory MySQLPacketAuthSwitchResponse.createWithNativePassword({
    required String password,
    required Uint8List challenge,
  }) {
    // Verifica se o tamanho do desafio é o esperado.
    assert(challenge.length == 20);
    if (password == '') {
      return MySQLPacketAuthSwitchResponse(authData: Uint8List(0));
    }
    // Converte a senha para bytes UTF-8.
    final passwordBytes = utf8.encode(password);

    // Calcula a resposta de autenticação utilizando a função xor e os hashes SHA1.
    final authData = xor(
      sha1(passwordBytes),
      sha1([...challenge, ...sha1(sha1(passwordBytes))]),
    );

    return MySQLPacketAuthSwitchResponse(
      authData: authData,
    );
  }

  /// Cria uma resposta de autenticação para o plugin caching_sha2_password.
  factory MySQLPacketAuthSwitchResponse.createWithCachingSha2Password({
    required String password,
    required Uint8List challenge,
  }) {
    assert(challenge.length == 20);
    if (password == '') {
      return MySQLPacketAuthSwitchResponse(authData: Uint8List(0));
    }

    final passwordBytes = utf8.encode(password);
    final authData = xor(
      sha256(passwordBytes),
      sha256([...sha256(sha256(passwordBytes)), ...challenge]),
    );

    return MySQLPacketAuthSwitchResponse(
      authData: authData,
    );
  }

  /// Codifica o pacote em um [Uint8List] para envio ao servidor.
  ///
  /// Esse método simplesmente escreve os dados de autenticação no buffer.
  @override
  Uint8List encode() {
    final buffer = ByteDataWriter(endian: Endian.little);
    buffer.write(authData);
    return buffer.toBytes();
  }
}
