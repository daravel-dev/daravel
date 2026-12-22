// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// test/performance_regression_test.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/src/mysql_client/caching_sha2_auth.dart';
import 'package:daravel_mysql/src/wire/src/utils/byte_data_writer.dart';
import 'package:daravel_mysql/src/wire/src/utils/hash.dart';
import 'package:daravel_mysql/src/wire/src/utils/hex.dart';
import 'package:test/test.dart';

void main() {
  group('performance regression', () {
    test(
        'hash utilities handle repeated auth-sized payloads within a sane budget',
        () {
      final payload = Uint8List.fromList(
        List<int>.generate(4096, (index) => index % 251),
      );
      final watch = Stopwatch()..start();

      for (var i = 0; i < 1500; i++) {
        sha1Digest(payload);
        sha256Digest(payload);
      }

      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(4000));
    });

    test('hex codec round-trips medium payloads without pathological slowdown',
        () {
      final payload = Uint8List.fromList(
        List<int>.generate(16 * 1024, (index) => index % 256),
      );
      final watch = Stopwatch()..start();

      for (var i = 0; i < 200; i++) {
        final encoded = hex.encode(payload);
        final decoded = hex.decode(encoded);
        expect(decoded, payload);
      }

      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(3000));
    });

    test('byte writer builds many small protocol packets efficiently', () {
      final payload = utf8.encode('SELECT 1');
      final watch = Stopwatch()..start();

      for (var i = 0; i < 50000; i++) {
        final writer = ByteDataWriter(endian: Endian.little);
        writer.writeUint8(0x03);
        writer.write(payload);
        writer.writeUint32(i, Endian.little);
        final bytes = writer.toBytes();
        expect(bytes.length, payload.length + 5);
      }

      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(2500));
    });

    test('caching_sha2 RSA password encryption stays practical for handshakes',
        () {
      const publicKeyPem = '''
-----BEGIN PUBLIC KEY-----
MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDckgVqA8sCZ+1xqauRZyUYEcSi
BpFPBbA09BzLx7xd00f2cHtB90g2eUTz6Q+1xOlcOxpE2NjFttW+tF2PrXuCm0Wv
Hlv570PG1lE0VoRl92BJZzjAqpz+1HN35wX8SujF27RXvOhYyDUEpQ6q3j006vs3
8BVC4PAGQCdnJIgVrQIDAQAB
-----END PUBLIC KEY-----
''';
      final seed = Uint8List.fromList(
        List<int>.generate(20, (index) => index + 1),
      );
      final watch = Stopwatch()..start();

      for (var i = 0; i < 150; i++) {
        final encrypted = buildCachingSha2EncryptedPassword(
          'dart',
          seed,
          publicKeyPem,
        );
        expect(encrypted.length, 128);
      }

      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(3500));
    });
  });
}
