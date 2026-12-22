import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The `zstd` command line, when the machine has one.
final String? _zstd = [
  '/usr/bin/zstd',
  '/usr/local/bin/zstd',
  '/opt/homebrew/bin/zstd',
].where((path) => File(path).existsSync()).firstOrNull;

/// A frame header (RFC 8878 §3.1.1.1), read field by field.
typedef _Header = ({bool single, int? window, int fcsBytes, int? contentSize});

_Header _header(Uint8List frame) {
  expect(frame.sublist(0, 4), [0x28, 0xB5, 0x2F, 0xFD], reason: 'magic');
  final descriptor = frame[4];
  final fcsFlag = descriptor >> 6;
  final single = descriptor & 0x20 != 0;
  expect(descriptor & 0x08, 0, reason: 'reserved bit');
  final dictionaryFlag = descriptor & 3;
  var at = 5;
  int? window;
  if (!single) {
    final byte = frame[at++];
    final log = 10 + (byte >> 3);
    final base = 1 << log;
    window = base + (base >> 3) * (byte & 7);
  }
  at += const [0, 1, 2, 4][dictionaryFlag];
  final fcsBytes = switch (fcsFlag) {
    0 => single ? 1 : 0,
    1 => 2,
    2 => 4,
    _ => 8,
  };
  int? contentSize;
  if (fcsBytes > 0) {
    var value = 0;
    for (var i = 0; i < fcsBytes; i++) {
      value |= frame[at + i] << (8 * i);
    }
    contentSize = fcsBytes == 2 ? value + 256 : value;
  }
  return (
    single: single,
    window: window,
    fcsBytes: fcsBytes,
    contentSize: contentSize,
  );
}

/// Decoders that size their output from the header (`@bokuweb/zstd-wasm`'s
/// `decompress`, for one) need Frame_Content_Size in every frame, so it is
/// checked for both writers at the edges of each field size and around the
/// 1 MiB window.
void main() {
  const mib = 1 << 20;
  const sizes = [
    0,
    1,
    255,
    256,
    257,
    65791,
    65792,
    65793,
    mib - 1,
    mib,
    mib + 1,
    3000000,
  ];
  final random = Random(776);
  // Text from a small alphabet with some repeats: compressible, so the
  // compressed writer writes compressed blocks, not only stored ones.
  final pool = Uint8List.fromList([
    for (var i = 0; i < 3000000; i++)
      i % 1000 < 600 ? 97 + random.nextInt(8) : 32 + (i ~/ 1000) % 90,
  ]);
  final writers = {
    'zstdFrame': TeobiefyCrypto.zstdFrame,
    'zstdStoredFrame': TeobiefyCrypto.zstdStoredFrame,
  };

  for (final MapEntry(key: name, value: write) in writers.entries) {
    group(name, () {
      for (final size in sizes) {
        test('declares its content size: $size bytes', () {
          final data = Uint8List.sublistView(pool, 0, size);
          final header = _header(write(data));
          expect(header.fcsBytes, greaterThan(0), reason: 'FCS present');
          expect(header.contentSize, size);
          if (name == 'zstdFrame') {
            // Single segment up to 1 MiB, else a 1 MiB window.
            expect(header.single, size <= mib);
            expect(header.window, size <= mib ? isNull : mib);
          } else {
            expect(header.single, isTrue);
          }
        });
      }

      test('zstd -lv reports the same decompressed sizes', () {
        final directory = Directory.systemTemp.createTempSync('zstdfcs');
        addTearDown(() => deleteTempDirectory(directory));
        for (final size in sizes) {
          final path = '${directory.path}/$size.zst';
          File(path)
              .writeAsBytesSync(write(Uint8List.sublistView(pool, 0, size)));
          final result = Process.runSync(_zstd!, ['-lv', path]);
          expect(result.exitCode, 0, reason: '$size: ${result.stderr}');
          final reported = RegExp(r'Decompressed Size: .*\((\d+) B\)')
              .firstMatch(result.stdout as String);
          expect(reported, isNotNull, reason: '$size: ${result.stdout}');
          expect(int.parse(reported!.group(1)!), size);
        }
      }, skip: _zstd == null ? 'no zstd command on this machine' : false);
    });
  }
}
