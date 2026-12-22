import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_teobiefy/src/zstd_decoder.dart';
import 'package:daravel_teobiefy/src/zstd_compressor.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The `zstd` command line, when the machine has one: the reference
/// decoder reads every frame the encoder writes.
final String? _zstd = [
  '/usr/bin/zstd',
  '/usr/local/bin/zstd',
  '/opt/homebrew/bin/zstd',
].where((path) => File(path).existsSync()).firstOrNull;

Uint8List _roundTrip(Uint8List data) {
  final frame = zstdCompress(data);
  final back = zstdDecompress(frame, maxOutput: data.length + 1);
  expect(back.length, data.length);
  expect(back, data);
  return frame;
}

/// Synthetic rows shaped like a paginated API answer: repeated keys, ids,
/// timestamps, nested arrays.
Uint8List _list(Random random, int rows) {
  const names = ['Budi', 'Siti', 'Agus', 'Dewi', 'Rina', 'Andi', 'Fajar'];
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode([
        for (var i = 0; i < rows; i++)
          {
            'id': 1000 + i,
            'name':
                '${names[random.nextInt(7)]} ${names[random.nextInt(7)]} $i',
            'score': random.nextInt(100),
            'created_at':
                '2026-12-${random.nextInt(28) + 1}T08:'
                '${random.nextInt(60)}:00.000000Z',
            'tags': [
              for (var t = 0; t < random.nextInt(4); t++)
                'tag${random.nextInt(10)}',
            ],
            'school': {'id': 7, 'name': 'SMA Negeri 1', 'city': 'Bandung'},
          },
      ]),
    ),
  );
}

/// An exam: the same questions and options for every student.
Uint8List _exam(Random random, int students) {
  final questions = [
    for (var q = 0; q < 40; q++)
      {
        'id': q + 1,
        'text': 'Pertanyaan nomor ${q + 1} tentang bab ${q % 5}?',
        'options': [
          for (final o in 'ABCDE'.split('')) {'key': o, 'text': 'Pilihan $o'},
        ],
      },
  ];
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'exam': {'id': 12, 'title': 'Ujian Tengah Semester', 'q': questions},
        'attempts': [
          for (var s = 0; s < students; s++)
            {
              'student_id': 5000 + s,
              'answers': [
                for (var q = 0; q < 40; q++)
                  {
                    'question_id': q + 1,
                    'answer': 'ABCDE'[random.nextInt(5)],
                    'is_correct': random.nextBool(),
                  },
              ],
            },
        ],
      }),
    ),
  );
}

/// Synthetic rows of questions: HTML text of varied words and numbers, the
/// options both as a JSON string and decoded, and the same settings object
/// in every row.
Uint8List _questionRows(Random random, {int questions = 40}) {
  const words = [
    'siswa', 'menghitung', 'nilai', 'persamaan', 'berikut', 'adalah', //
    'jika', 'maka', 'hasil', 'dari', 'luas', 'segitiga', 'energi', 'gaya',
    'teks', 'paragraf', 'utama', 'kalimat', 'data', 'rata-rata', 'tabel',
  ];
  String text(int count) => [
    for (var i = 0; i < count; i++)
      random.nextInt(5) == 0
          ? '${random.nextInt(1000)}'
          : words[random.nextInt(words.length)],
  ].join(' ');
  final settings = {
    'id': 1270,
    'name': text(3),
    'kind': 'final',
    'opens_on': '2026-12-14',
    'state': 'open',
    'about': text(30),
    'shuffle': 1,
  };
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode([
        for (var q = 0; q < questions; q++)
          () {
            final options = [
              for (final key in 'ABCDE'.split(''))
                {'key': key, 'text': '<p>${text(8)}</p>', 'right': false},
            ];
            return {
              'id': 9810000 + random.nextInt(1000),
              'uuid': [
                for (var i = 0; i < 4; i++)
                  random.nextInt(1 << 30).toRadixString(16),
              ].join('-'),
              'question': '<p>${text(60)}</p><p>${text(20)}</p>',
              'options': jsonEncode(options),
              'options_list': options,
              'weight': random.nextInt(10),
              'created_at':
                  '2026-0${random.nextInt(9) + 1}-1${q % 10}T03:32:52Z',
              'settings': settings,
            };
          }(),
      ]),
    ),
  );
}

/// [size] bytes below 6, each next value half as likely: a small, skewed
/// alphabet, so the Huffman weights are unequal and few enough to be
/// written four bits each.
Uint8List _skewed(Random random, int size) => Uint8List.fromList([
  for (var i = 0; i < size; i++)
    () {
      var s = 0;
      while (s < 5 && random.nextBool()) {
        s++;
      }
      return s;
    }(),
]);

/// A de Bruijn sequence of order 2 over [m] (at most 255) four-byte words
/// that each start with a byte of their own: every pair of words once, so
/// after its first time every word is a match of exactly four bytes with
/// no literals, and a block holds more than 0x7F00 sequences.
Uint8List _deBruijn(Random random, int m) {
  final words = [
    for (var i = 0; i < m; i++)
      [i, random.nextInt(255), random.nextInt(255), 0xFF],
  ];
  final a = List<int>.filled(2 * m + 2, 0);
  final sequence = <int>[];
  void build(int t, int p) {
    if (t > 2) {
      if (2 % p == 0) {
        for (var j = 1; j <= p; j++) {
          sequence.add(a[j]);
        }
      }
      return;
    }
    a[t] = a[t - p];
    build(t + 1, p);
    for (var j = a[t - p] + 1; j < m; j++) {
      a[t] = j;
      build(t + 1, t);
    }
  }

  build(1, 1);
  return Uint8List.fromList([for (final w in sequence) ...words[w]]);
}

/// The blocks of [frame]: their type, and for a compressed block the first
/// byte of its Huffman tree description (or null for other literals) and
/// its number of sequences.
List<({int type, int? tree, int sequences})> _blocks(Uint8List frame) {
  final descriptor = frame[4];
  final single = descriptor & 0x20 != 0;
  final fcsFlag = descriptor >> 6;
  var at =
      5 +
      (single ? 0 : 1) +
      (fcsFlag == 0 ? (single ? 1 : 0) : const [0, 2, 4, 8][fcsFlag]);
  final blocks = <({int type, int? tree, int sequences})>[];
  while (true) {
    final header = frame[at] | frame[at + 1] << 8 | frame[at + 2] << 16;
    final type = (header >> 1) & 3;
    final size = header >> 3;
    at += 3;
    if (type != 2) {
      blocks.add((type: type, tree: null, sequences: 0));
      at += type == 1 ? 1 : size;
    } else {
      final first = frame[at];
      final format = (first >> 2) & 3;
      int? tree;
      int next;
      if (first & 3 < 2) {
        final (bytes, regenerated) = switch (format) {
          1 => (2, (first | frame[at + 1] << 8) >> 4),
          3 => (3, (first | frame[at + 1] << 8 | frame[at + 2] << 16) >> 4),
          _ => (1, first >> 3),
        };
        next = at + bytes + (first & 3 == 1 ? 1 : regenerated);
      } else {
        final (bytes, bits) = switch (format) {
          0 || 1 => (3, 10),
          2 => (4, 14),
          _ => (5, 18),
        };
        var value = 0;
        for (var i = 0; i < bytes; i++) {
          value |= frame[at + i] << (8 * i);
        }
        tree = frame[at + bytes];
        next = at + bytes + ((value >> (4 + bits)) & ((1 << bits) - 1));
      }
      final count = frame[next];
      final sequences = count < 128
          ? count
          : count < 255
          ? ((count - 128) << 8) + frame[next + 1]
          : frame[next + 1] + (frame[next + 2] << 8) + 0x7F00;
      blocks.add((type: 2, tree: tree, sequences: sequences));
      at += size;
    }
    if (header & 1 == 1) {
      return blocks;
    }
  }
}

/// Bytes that mix every kind of block the encoder makes: runs, copies at
/// recent and new offsets (with and without literals before them), text
/// from a small alphabet, and noise.
Uint8List _mixed(Random random, int size) {
  final out = BytesBuilder(copy: false);
  final recent = <int>[1, 4, 8];
  var length = 0;
  final buffer = <int>[];
  while (length < size) {
    final kind = random.nextInt(6);
    final run = 1 + random.nextInt(random.nextBool() ? 8 : 300);
    switch (kind) {
      case 0:
        buffer.addAll(List.filled(run, random.nextInt(256)));
      case 1 || 2 when buffer.isNotEmpty:
        final distance = kind == 1
            ? recent[random.nextInt(3)]
            : 1 + random.nextInt(buffer.length);
        if (distance <= buffer.length) {
          for (var i = 0; i < run + 3; i++) {
            buffer.add(buffer[buffer.length - distance]);
          }
          recent
            ..insert(0, distance)
            ..removeLast();
        }
      case 3:
        for (var i = 0; i < run; i++) {
          buffer.add(97 + random.nextInt(4));
        }
      default:
        for (var i = 0; i < run; i++) {
          buffer.add(random.nextInt(256));
        }
    }
    length = buffer.length;
  }
  out.add(buffer.sublist(0, size));
  return out.takeBytes();
}

void main() {
  group('round trips', () {
    test('empty, one byte, a few bytes', () {
      expect(zstdCompress(const []), [
        0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x00, 0x01, 0x00, 0x00, //
      ]);
      for (var size = 0; size < 40; size++) {
        _roundTrip(Uint8List.fromList([for (var i = 0; i < size; i++) i % 3]));
      }
      expect(zstdCompress([65]).length, 10);
    });

    test('a List<int> that is not a Uint8List', () {
      final data = List<int>.generate(5000, (i) => i % 7);
      expect(zstdDecompress(zstdCompress(data), maxOutput: 5000), data);
    });

    test('random bytes grow by the block headers only', () {
      final random = Random(1);
      for (final size in [100, 4096, 131072, 300000]) {
        final data = Uint8List.fromList([
          for (var i = 0; i < size; i++) random.nextInt(256),
        ]);
        final frame = _roundTrip(data);
        final blocks = (size + 131071) ~/ 131072;
        expect(frame.length, lessThanOrEqualTo(size + 3 * blocks + 9));
      }
    });

    test('one repeated byte is an RLE block per 128 KiB', () {
      final data = Uint8List(300000)..fillRange(0, 300000, 0x2A);
      final frame = _roundTrip(data);
      // Header (4 + 1 + 4) and three RLE blocks of four bytes.
      expect(frame.length, 9 + 3 * 4);
    });

    test('small skewed alphabets: unequal weights, four bits each', () {
      for (var seed = 1; seed <= 20; seed++) {
        final data = _skewed(Random(seed), 500 + seed * 300);
        final blocks = _blocks(_roundTrip(data));
        // Six weights fit in four bytes written directly, which FSE-coded
        // weights cannot beat: a tree header of 128 and more.
        expect(blocks.single.type, 2, reason: 'seed $seed');
        expect(blocks.single.tree, greaterThanOrEqualTo(128));
      }
    });

    test('more than 0x7F00 sequences in a block', () {
      final data = _deBruijn(Random(1), 182);
      final blocks = _blocks(_roundTrip(data));
      expect(
        blocks.map((b) => b.sequences).reduce(max),
        greaterThanOrEqualTo(0x7F00),
      );
    });

    test('repetitive data across 128 KiB blocks', () {
      for (final size in [131071, 131072, 131073, 262145, 400000]) {
        final data = Uint8List.fromList(
          utf8.encode(('{"id":1,"ok":true},' * (size ~/ 19 + 1))),
        ).sublist(0, size);
        final frame = _roundTrip(data);
        expect(frame.length, lessThan(size ~/ 100));
      }
    });

    test('a stored block between compressed ones keeps the recent offsets '
        'of the decoder', () {
      // A compressed block, then noise with one short copy at distance 777
      // that saves too little, so the block is stored, then a copy at 777
      // after literals: had the encoder kept 777 as its latest offset, it
      // would code that copy as a repeat the decoder never saw.
      final random = Random(5);
      final first = utf8.encode('abcdefgh' * 16384);
      final noise = [for (var i = 0; i < 131072; i++) random.nextInt(256)];
      for (var i = 0; i < 6; i++) {
        noise[900 + i] = noise[900 - 777 + i];
      }
      final third = [for (var i = 0; i < 2000; i++) random.nextInt(256)];
      for (var i = 0; i < 16; i++) {
        third[1000 + i] = third[1000 - 777 + i];
      }
      final data = Uint8List.fromList([...first, ...noise, ...third]);
      _roundTrip(data);
    });

    test('1 to 5 MB, with a 1 MiB window past 1 MiB', () {
      final random = Random(2);
      final exam = _exam(random, 2000);
      expect(exam.length, greaterThan(4000000));
      for (final size in [1 << 20, (1 << 20) + 1, exam.length]) {
        final data = exam.sublist(0, size);
        final frame = _roundTrip(data);
        if (size <= 1 << 20) {
          // Single segment: the window is the content.
          expect(frame[4] & 0x20, 0x20);
        } else {
          // A window descriptor of 2^20, then a 4-byte content size.
          expect(frame[4], 0x80);
          expect(frame[5], 0x50);
          expect(
            ByteData.sublistView(frame, 6, 10).getUint32(0, .little),
            size,
          );
        }
        expect(frame.length, lessThan(size ~/ 5));
      }
    });

    test('JSON shaped like API answers is about as small as zstd -3', () {
      final random = Random(3);
      for (final data in [_list(random, 100), _exam(random, 60)]) {
        final frame = _roundTrip(data);
        expect(frame.length, lessThan(data.length ~/ 5));
      }
      // Varied text: this one is 6.6× with `zstd -3` (1.5.5).
      final varied = _questionRows(random);
      expect(varied.length / _roundTrip(varied).length, greaterThan(6));
    });

    test('fuzz: mixed data, seeded', () {
      for (var seed = 0; seed < 3000; seed++) {
        final random = Random(seed);
        final size = seed % 100 == 0
            ? 131072 + random.nextInt(140000)
            : random.nextInt(seed.isEven ? 600 : 6000);
        final data = _mixed(random, size);
        final frame = zstdCompress(data);
        final back = zstdDecompress(frame, maxOutput: size);
        if (back.length != size || !_same(back, data)) {
          fail('seed $seed, $size bytes: does not round trip');
        }
      }
    });
  });

  group('the zstd command line', () {
    late Directory directory;
    setUp(() => directory = Directory.systemTemp.createTempSync('zstd776'));
    tearDown(() => deleteTempDirectory(directory));

    test('tests and decodes every frame, within a 1 MiB window', () {
      final random = Random(4);
      final cases = <String, Uint8List>{
        'empty': Uint8List(0),
        'one': Uint8List.fromList([7]),
        'random': Uint8List.fromList([
          for (var i = 0; i < 200000; i++) random.nextInt(256),
        ]),
        'run': Uint8List(200000),
        'list': _list(random, 100),
        'exam': _exam(random, 400),
        'questions': _questionRows(random),
        // Past 1 MiB: a 1 MiB window, and copies 1.5 MB back that it must
        // not reach.
        'mib1': _mixed(Random(9), (1 << 20) + 1),
        'far': () {
          final half = Uint8List.fromList([
            for (var i = 0; i < 1500000; i++) random.nextInt(256),
          ]);
          return Uint8List.fromList([...half, ...half]);
        }(),
        for (var seed = 0; seed < 40; seed++)
          'mixed$seed': _mixed(Random(seed), seed * 7919),
      };
      for (final MapEntry(:key, :value) in cases.entries) {
        final path = '${directory.path}/$key.zst';
        final frame = zstdCompress(value);
        if (value.length > 1 << 20) {
          expect(frame.sublist(4, 6), [0x80, 0x50], reason: key);
        }
        File(path).writeAsBytesSync(frame);
        final check = Process.runSync(_zstd!, ['-t', '-q', path]);
        expect(check.exitCode, 0, reason: '$key: ${check.stderr}');
        final decoded = Process.runSync(_zstd!, [
          '-d',
          '-c',
          '-q',
          '--memory=1MB',
          path,
        ], stdoutEncoding: null);
        expect(decoded.exitCode, 0, reason: '$key: ${decoded.stderr}');
        expect(decoded.stdout, value, reason: key);
      }
      // JSON: no more than 5% above `zstd -3` without its checksum.
      for (final key in ['list', 'exam', 'questions']) {
        final plain = '${directory.path}/$key.json';
        File(plain).writeAsBytesSync(cases[key]!);
        final reference = Process.runSync(_zstd!, [
          '-3',
          '--no-check',
          '-c',
          '-q',
          plain,
        ], stdoutEncoding: null);
        final size = (reference.stdout as List<int>).length;
        expect(
          zstdCompress(cases[key]!).length,
          lessThanOrEqualTo(size * 1.05),
          reason: key,
        );
      }
    }, skip: _zstd == null ? 'no zstd command on this machine' : false);
  });

  test('TEOBIEFY_ZSTD values', () {
    expect(zstdStoredSetting(null), isFalse);
    expect(zstdStoredSetting(''), isFalse);
    expect(zstdStoredSetting('compressed'), isFalse);
    expect(zstdStoredSetting(' Stored '), isTrue);
    expect(zstdStoredSetting('none'), isNull);
    expect(zstdSettingWarning('stored'), isNull);
    expect(zstdSettingWarning('none'), contains('TEOBIEFY_ZSTD=none'));
  });
}

bool _same(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}
