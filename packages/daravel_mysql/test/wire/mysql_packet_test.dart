// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// test/mysql_packet_test.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/src/utils/hex.dart';
import 'package:test/test.dart';
import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:daravel_mysql/src/wire/mysql_protocol_extension.dart';
import 'package:daravel_mysql/src/wire/src/utils/byte_data_writer.dart';

void main() {
  // From #8 (Kevin Moore): a truncated packet is a protocol error, never a
  // shorter value; an error packet sent before the handshake has no SQLSTATE.
  group("truncated packets and error packets", () {
    test("truncated length-encoded ints throw MySQLProtocolException", () {
      for (final sample in <List<int>>[
        [],
        [0xfc, 0x01],
        [0xfd, 0x01, 0x02],
        [0xfe, 0x01, 0x02, 0x03, 0x04],
      ]) {
        final bytes = Uint8List.fromList(sample);
        expect(() => bytes.getVariableEncIntAt(0),
            throwsA(isA<MySQLProtocolException>()),
            reason: '$sample');
        expect(() => ByteData.sublistView(bytes).getVariableEncInt(0),
            throwsA(isA<MySQLProtocolException>()),
            reason: '$sample');
      }
    });

    test("a length-encoded value longer than the packet throws", () {
      // Declares 50 bytes, has 4: returning "abcd" would hide the corruption.
      final truncated = Uint8List.fromList([50, 0x61, 0x62, 0x63, 0x64]);
      expect(() => truncated.getUtf8LengthEncodedString(0),
          throwsA(isA<MySQLProtocolException>()));
      expect(() => truncated.getLengthEncodedBytes(0),
          throwsA(isA<MySQLProtocolException>()));

      final whole = Uint8List.fromList([4, 0x61, 0x62, 0x63, 0x64]);
      expect(whole.getUtf8LengthEncodedString(0), ("abcd", 5));
      expect(whole.getLengthEncodedBytes(0).$1, [0x61, 0x62, 0x63, 0x64]);
    });

    test("an error packet shorter than its code throws", () {
      expect(() => MySQLPacketError.decode(Uint8List.fromList([0xff, 0x01])),
          throwsA(isA<MySQLProtocolException>()));
    });

    test("an error packet with SQLSTATE keeps the whole message", () {
      final error = MySQLPacketError.decode(Uint8List.fromList([
        0xff, 0x7a, 0x04, // 1146
        ..."#42S02".codeUnits,
        ..."Table 'x' doesn't exist".codeUnits,
      ]));
      expect(error.errorCode, 1146);
      expect(error.errorMessage, "Table 'x' doesn't exist");
    });

    test(
        "an error packet without SQLSTATE (before the handshake) keeps "
        "the whole message", () {
      final error = MySQLPacketError.decode(Uint8List.fromList([
        0xff, 0x10, 0x04, // 1040
        ..."Too many connections".codeUnits,
      ]));
      expect(error.errorCode, 1040);
      // The 6 bytes skipped for the SQLSTATE cut "Too ma" before.
      expect(error.errorMessage, "Too many connections");
    });

    test(
        "an error packet in latin1 (lc_messages before the handshake) "
        "still decodes", () {
      final error = MySQLPacketError.decode(Uint8List.fromList([
        0xff, 0x6a, 0x04, // 1130
        ...latin1.encode("Host 'x' não tem permissão"),
      ]));
      expect(error.errorCode, 1130);
      expect(error.errorMessage, startsWith("Host 'x' n"));
      expect(error.errorMessage, endsWith("o tem permiss\u{fffd}o"));
    });
  });

  group("testing variable length int", () {
    group('test decoding one byte ints', () {
      test("decoding int value 16", () {
        final buff = ByteData.sublistView(Uint8List.fromList([16]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 16);
        expect(actual.$2, 1);
      });
      test("decoding int value 0", () {
        final buff = ByteData.sublistView(Uint8List.fromList([0]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 0);
        expect(actual.$2, 1);
      });
      test("decoding int value 250", () {
        final buff = ByteData.sublistView(Uint8List.fromList([250]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 250);
        expect(actual.$2, 1);
      });
    });

    group('test decoding two byte ints', () {
      test("decoding int value 251", () {
        final buff =
            ByteData.sublistView(Uint8List.fromList([0xfc, 0xfb, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 251);
        expect(actual.$2, 3);
      });
      test("decoding int value 252", () {
        final buff =
            ByteData.sublistView(Uint8List.fromList([0xfc, 0xfc, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 252);
        expect(actual.$2, 3);
      });
    });

    group('test decoding three byte ints', () {
      test("decoding int value 0", () {
        final buff =
            ByteData.sublistView(Uint8List.fromList([0xfd, 0x00, 0x00, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 0);
        expect(actual.$2, 4);
      });
      test("decoding int value 1048576", () {
        final buff =
            ByteData.sublistView(Uint8List.fromList([0xfd, 0x00, 0x00, 0x10]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 1048576);
        expect(actual.$2, 4);
      });
      test("decoding int value 1048613", () {
        final buff =
            ByteData.sublistView(Uint8List.fromList([0xfd, 0x25, 0x00, 0x10]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 1048613);
        expect(actual.$2, 4);
      });
    });
    group('test decoding eight byte ints', () {
      test("decoding int value 0", () {
        final buff = ByteData.sublistView(Uint8List.fromList(
            [0xfe, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 0);
        expect(actual.$2, 9);
      });
      test("decoding int value 21", () {
        final buff = ByteData.sublistView(Uint8List.fromList(
            [0xfe, 0x15, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 21);
        expect(actual.$2, 9);
      });
      test("decoding int value 4294967295", () {
        final buff = ByteData.sublistView(Uint8List.fromList(
            [0xfe, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toInt(), 4294967295);
        expect(actual.$2, 9);
      });
      test("decoding int value 1099511627775", () {
        final buff = ByteData.sublistView(Uint8List.fromList(
            [0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00]));
        final actual = buff.getVariableEncInt(0);
        expect(actual.$1.toString(), '1099511627775');
        expect(actual.$2, 9);
      });
      test("test encoding int value 0", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(0);
        expect(writer.toBytes(), [0x00]);
      });
      test("test encoding int value 1", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(1);
        expect(writer.toBytes(), [0x01]);
      });
      test("test encoding int value 250", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(250);
        expect(writer.toBytes(), [0xfa]);
      });
      test("test encoding int value 251", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(251);
        expect(writer.toBytes(), [0xfc, 0xfb, 0x00]);
      });
      test("test encoding int value 252", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(252);
        expect(writer.toBytes(), [0xfc, 0xfc, 0x00]);
      });
      test("test encoding int value 65536", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(65536);
        expect(writer.toBytes(), [0xfd, 0x00, 0x00, 0x01]);
      });
      test("test encoding int value 65537", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(65537);
        expect(writer.toBytes(), [0xfd, 0x01, 0x00, 0x01]);
      });
      test("test encoding int value 16777216", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(16777216);
        expect(writer.toBytes(),
            [0xfe, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]);
      });
      test("test encoding int value 16777217", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(16777217);
        expect(writer.toBytes(),
            [0xfe, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]);
      });
      test("test encoding int value 9223372036854775807", () {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeVariableEncInt(9223372036854775807);
        expect(writer.toBytes(),
            [0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f]);
      });
    });
  });

  group("testing string parsing", () {
    test("testing getNullTerminatedString 1", () {
      final buffer = Uint8List.fromList([0x61, 0x62, 0x00]);
      final actual = buffer.getUtf8NullTerminatedString(0);
      expect(actual.$1, "ab");
      expect(actual.$2, 3);
    });
    test("testing getNullTerminatedString 2", () {
      final buffer = Uint8List.fromList([0x10, 0x61, 0x62, 0x00, 0x12, 0xff]);
      final actual = buffer.getUtf8NullTerminatedString(1);
      expect(actual.$1, "ab");
      expect(actual.$2, 3);
    });
    test("testing getNullTerminatedString multibyte 1", () {
      final buffer = Uint8List.fromList([
        0xd1,
        0x82,
        0xd0,
        0xb5,
        0xd1,
        0x81,
        0xd1,
        0x82,
        0x00,
      ]);
      final actual = buffer.getUtf8NullTerminatedString(0);
      expect(actual.$1, "тест");
      expect(actual.$2, 9);
    });
    test("testing getNullTerminatedString multibyte 2", () {
      final buffer = Uint8List.fromList([
        0x01,
        0x02,
        0xd1,
        0x82,
        0xd0,
        0xb5,
        0xd1,
        0x81,
        0xd1,
        0x82,
        0x00,
        0x01,
        0x02,
      ]);
      final actual = buffer.getUtf8NullTerminatedString(2);
      expect(actual.$1, "тест");
      expect(actual.$2, 9);
    });
    test("testing getStringEOF 1", () {
      final buffer = Uint8List.fromList([0x61, 0x62]);
      final actual = buffer.getUtf8StringEOF(0);
      expect(actual, "ab");
    });
    test("testing getStringEOF 2", () {
      final buffer = Uint8List.fromList([0xff, 0xff, 0x61, 0x62]);
      final actual = buffer.getUtf8StringEOF(2);
      expect(actual, "ab");
    });
    test("testing getStringEOF multibyte 1", () {
      final buffer =
          Uint8List.fromList([0xd1, 0x82, 0xd0, 0xb5, 0xd1, 0x81, 0xd1, 0x82]);
      final actual = buffer.getUtf8StringEOF(0);
      expect(actual, "тест");
    });
    test("testing getStringEOF multibyte 2", () {
      final buffer = Uint8List.fromList(
          [0x00, 0x01, 0xd1, 0x82, 0xd0, 0xb5, 0xd1, 0x81, 0xd1, 0x82]);
      final actual = buffer.getUtf8StringEOF(2);
      expect(actual, "тест");
    });
    test("testing getLengthEncodedString 1", () {
      final buffer = Uint8List.fromList([0x03, 0x64, 0x65, 0x66]);
      final actual = buffer.getUtf8LengthEncodedString(0);
      expect(actual.$1, "def");
      expect(actual.$2, 4);
    });
    test("testing getLengthEncodedString 2", () {
      final buffer = Uint8List.fromList([0x03, 0x64, 0x65, 0x66, 0xff, 0xcc]);
      final actual = buffer.getUtf8LengthEncodedString(0);
      expect(actual.$1, "def");
      expect(actual.$2, 4);
    });
    test("testing getLengthEncodedString 3", () {
      final buffer =
          Uint8List.fromList([0xff, 0xde, 0x03, 0x64, 0x65, 0x66, 0xff, 0xcc]);
      final actual = buffer.getUtf8LengthEncodedString(2);
      expect(actual.$1, "def");
      expect(actual.$2, 4);
    });
    test("testing getLengthEncodedString for long string", () {
      final buffer = Uint8List.fromList([
        0xfc,
        0x40,
        0x01,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x64,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65,
        0x65
      ]);
      final actual = buffer.getUtf8LengthEncodedString(0);
      expect(actual.$1,
          "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee");
      expect(actual.$2, 323);
    });
  });

  group("testing packets parsing", () {
    test("testing initial handshake packet", () {
      final buffer = Uint8List.fromList(
        hex.decode(
          '4d0000000a352e372e33352d3338007b000000181e73526349597c00ffff080200ffc1150000000000000000000007317a2531721d587825181d006d7973716c5f6e61746976655f70617373776f726400',
        ),
      );

      final packet = MySQLPacket.decodeInitialHandshake(buffer);
      expect(packet.payload, isA<MySQLPacketInitialHandshake>());
      expect(packet.sequenceID, 0);
      expect(packet.payloadLength, 77);

      final payload = packet.payload as MySQLPacketInitialHandshake;
      expect(payload.protocolVersion, 10);
      expect(payload.serverVersion, "5.7.35-38");
      expect(payload.connectionID, 123);
      expect(
        payload.authPluginDataPart1,
        Uint8List.fromList(hex.decode('181e73526349597c')),
      );
      expect(
        payload.authPluginDataPart2,
        Uint8List.fromList(hex.decode('07317a2531721d587825181d00')),
      );

      expect(payload.authPluginName, "mysql_native_password");

      //actual network data 0xffffffc1
      expect(payload.capabilityFlags, 0xc1ffffff);

      expect(
        payload.capabilityFlags & mysqlCapFlagClientMultiStatements,
        greaterThan(0),
      );
      expect(
        payload.capabilityFlags & mysqlCapFlagClientMultiResults,
        greaterThan(0),
      );
      expect(
        payload.capabilityFlags & mysqlCapFlagClientPluginAuth,
        greaterThan(0),
      );
      expect(
        payload.capabilityFlags & mysqlCapFlagClientPluginAuth,
        greaterThan(0),
      );
    });

    test("testing response ok packet", () {
      final buffer = Uint8List.fromList(hex.decode('0700000200000002000000'));
      final packet = MySQLPacket.decodeGenericPacket(buffer);
      expect(packet.payload, isA<MySQLPacketOK>());
      expect(packet.payloadLength, 7);
      expect(packet.sequenceID, 2);
      expect(packet.isOkPacket(), true);
      expect(packet.isEOFPacket(), false);
      expect(packet.isErrorPacket(), false);
      final payload = packet.payload as MySQLPacketOK;
      expect(payload.header, 0x00);
      expect(payload.affectedRows.toInt(), 0);
    });

    test("MySQLPacketHandshakeResponse41 handles empty passwords", () {
      final initial = MySQLPacketInitialHandshake(
        protocolVersion: 10,
        serverVersion: "8.0.0",
        connectionID: 1,
        authPluginDataPart1: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]),
        capabilityFlags: 0,
        charset: 33,
        statusFlags: Uint8List.fromList([0, 0]),
        authPluginDataPart2: Uint8List.fromList(
            [9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 0]),
        authPluginName: "caching_sha2_password",
      );

      final nativeResp =
          MySQLPacketHandshakeResponse41.createWithNativePassword(
        username: "root",
        password: "",
        initialHandshakePayload: initial,
      );
      expect(nativeResp.authResponse, isEmpty);

      final sha2Resp =
          MySQLPacketHandshakeResponse41.createWithCachingSha2Password(
        username: "root",
        password: "",
        initialHandshakePayload: initial,
      );
      expect(sha2Resp.authResponse, isEmpty);
    });

    // Local change (#207, VENDORED.md): connection attributes.
    test(
        "MySQLPacketHandshakeResponse41 ends with the connection attributes "
        "and sets CLIENT_CONNECT_ATTRS, only when there are some", () {
      final initial = MySQLPacketInitialHandshake(
        protocolVersion: 10,
        serverVersion: "8.0.0",
        connectionID: 1,
        authPluginDataPart1: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]),
        capabilityFlags: 0,
        charset: 33,
        statusFlags: Uint8List.fromList([0, 0]),
        authPluginDataPart2: Uint8List.fromList(
            [9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 0]),
        authPluginName: "caching_sha2_password",
      );
      MySQLPacketHandshakeResponse41 response() =>
          MySQLPacketHandshakeResponse41.createWithCachingSha2Password(
            username: "root",
            password: "",
            initialHandshakePayload: initial,
          );
      int flags(Uint8List bytes) =>
          ByteData.sublistView(bytes).getUint32(0, Endian.little);

      final plain = response().encode();
      expect(flags(plain) & mysqlCapFlagClientConnectAttrs, 0);

      final tagged =
          (response()..connectAttributes = {'daravel_tag': 'ab12'}).encode();
      expect(flags(tagged) & mysqlCapFlagClientConnectAttrs,
          mysqlCapFlagClientConnectAttrs);
      // Length 17, then "daravel_tag" (11) and "ab12" (4).
      expect(tagged.sublist(plain.length), [
        17,
        11,
        ...utf8.encode('daravel_tag'),
        4,
        ...utf8.encode('ab12'),
      ]);
    });
  });
}
