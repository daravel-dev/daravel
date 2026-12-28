import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/database_driver.dart';
import 'package:daravel_mysql/src/mysql_rows.dart';
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/result_columns.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/row_reader.dart';
import 'package:test/test.dart';

List<int> counted(List<int> bytes) => [
  ...bytes.length < 0xfb
      ? [bytes.length]
      : [0xfc, bytes.length & 0xff, bytes.length >> 8],
  ...bytes,
];

/// The description of a column as the server sends it.
Uint8List description(
  String name,
  int type, {
  int length = 20,
  int charset = 255,
  int flags = 0,
  int decimals = 0,
  String schema = 'shop',
}) => Uint8List.fromList([
  for (final text in ['def', schema, 't', 't', name, name])
    ...counted(utf8.encode(text)),
  0x0c,
  charset & 0xff,
  charset >> 8,
  length & 0xff,
  length >> 8 & 0xff,
  0,
  0,
  type,
  flags & 0xff,
  flags >> 8,
  decimals,
  0,
  0,
]);

ResultColumns columnsOf(List<Uint8List> descriptions, [ResultColumns? known]) {
  final reader = ColumnsReader(known, descriptions.length);
  ResultColumns? columns;
  for (final bytes in descriptions) {
    expect(columns, isNull);
    // Never at the start of what the socket gave.
    columns = reader.add(
      Uint8List.fromList([9, 9, 9, ...bytes, 9]),
      3,
      3 + bytes.length,
    );
  }
  return columns!;
}

/// What the client's own rows and [MySqlColumns.read] make of [payload].
Map<String, Object?> asBefore(
  ResultColumns columns,
  Uint8List payload, {
  required bool binary,
}) {
  final plan = MySqlColumns.of(columns, binary: binary);
  final values = binary
      ? readBinaryRow(
          payload,
          0,
          payload.length,
          columns.packets,
          columns.textual,
          numbers: true,
        )
      : readTextRow(
          payload,
          0,
          payload.length,
          columns.binary,
          integers: columns.integers,
        );
  return {
    for (final (i, column) in columns.packets.indexed)
      column.name: plan.read(i, values[i]),
  };
}

List<Map<String, Object?>> rowsOf(
  ResultColumns columns,
  List<Uint8List> payloads, {
  required bool binary,
}) {
  final rows = MySqlRows.collect(columns, null, binary: binary)!;
  for (final payload in payloads) {
    final socket = Uint8List.fromList([1, 2, 3, 4, 5, ...payload, 7]);
    rows.add(socket, 5, 5 + payload.length);
    // The next read writes over it.
    socket.fillRange(0, socket.length, 0xee);
  }
  return rows.rows;
}

void same(Object? a, Object? b, String reason) {
  expect(a, b is double && b.isNaN ? isNaN : b, reason: reason);
  if (b is! Uint8List) {
    expect(a.runtimeType, b.runtimeType, reason: reason);
  }
}

const unsigned = 0x20;

/// Every type a server sends, and the bytes of a value of it.
final types = <(Uint8List, List<int> Function(Random random))>[
  for (final flags in [0, unsigned]) ...[
    (description('b$flags', 1, length: 1, flags: flags), (r) => [byte(r)]),
    (description('t$flags', 1, length: 4, flags: flags), (r) => [byte(r)]),
    (description('s$flags', 2, flags: flags), (r) => many(r, 2)),
    (description('l$flags', 3, flags: flags), (r) => many(r, 4)),
    (description('m$flags', 9, flags: flags), (r) => many(r, 4)),
    (description('ll$flags', 8, flags: flags), (r) => many(r, 8)),
  ],
  (description('year', 0x0d, flags: unsigned), (r) => many(r, 2)),
  (description('float', 4), (r) => many(r, 4)),
  (description('double', 5), (r) => many(r, 8)),
  (description('date', 0x0a), date),
  for (final digits in [0, 1, 3, 6]) ...[
    (description('datetime$digits', 0x0c, decimals: digits), date),
    (description('timestamp$digits', 7, decimals: digits), date),
    (
      description('time$digits', 0x0b, decimals: digits),
      (r) => counted(
        [
          ...[r.nextInt(2), r.nextInt(3), 0, 0, 0, 9, 8, 7],
          ...[...many(r, 2), 0, 0],
        ].sublist(0, const [0, 8, 12][r.nextInt(3)]),
      ),
    ),
  ],
  (description('text', 0xfd), text),
  (description('json', 0xf5, charset: 63), text),
  (description('decimal', 0xf6, charset: 63), text),
  (description('enum', 0xfe), text),
  (description('blob', 0xfc, charset: 63), text),
  (description('longtext', 0xfc), text),
  (
    description('bit', 0x10, charset: 63),
    (r) => counted(many(r, 1 + r.nextInt(8))),
  ),
];

int byte(Random random) =>
    random.nextBool() ? random.nextInt(3) : random.nextInt(256);

List<int> many(Random random, int count) => [
  for (var i = 0; i < count; i++) byte(random),
];

List<int> text(Random random) => counted([
  for (var i = random.nextInt(random.nextInt(9) == 0 ? 400 : 12); i > 0; i--)
    random.nextInt(9) == 0 ? random.nextInt(256) : 0x20 + random.nextInt(90),
]);

List<int> date(Random random) {
  // Mostly a real one; also years, months, days and times that are none.
  int upTo(int usual) =>
      random.nextInt(30) == 0 ? random.nextInt(256) : random.nextInt(usual);
  final year = random.nextInt(40) == 0
      ? random.nextInt(65536)
      : 1990 + upTo(60);
  final micros = random.nextInt(random.nextInt(9) == 0 ? 1 << 24 : 1000000);
  final all = [
    year & 0xff,
    year >> 8,
    upTo(14),
    upTo(33),
    upTo(24),
    upTo(60),
    upTo(60),
    micros & 0xff,
    micros >> 8 & 0xff,
    micros >> 16,
    0,
  ];
  return counted(all.sublist(0, const [0, 4, 7, 11][random.nextInt(4)]));
}

Uint8List binaryRow(List<List<int>?> cells) {
  final nulls = Uint8List((cells.length + 9) >> 3);
  for (final (i, cell) in cells.indexed) {
    if (cell == null) {
      nulls[(i + 2) >> 3] |= 1 << ((i + 2) & 7);
    }
  }
  return Uint8List.fromList([0, ...nulls, for (final cell in cells) ...?cell]);
}

void main() {
  test('rows of the binary protocol have the values they had', () {
    final random = Random(133);
    for (var round = 0; round < 400; round++) {
      final chosen = [...types]..shuffle(random);
      final some = chosen.sublist(0, 1 + random.nextInt(chosen.length));
      final columns = columnsOf([for (final (bytes, _) in some) bytes]);
      final payloads = [
        for (var i = random.nextInt(12); i > 0; i--)
          binaryRow([
            for (final (_, value) in some)
              random.nextInt(5) == 0 ? null : value(random),
          ]),
      ];
      final rows = rowsOf(columns, payloads, binary: true);
      expect(rows, hasLength(payloads.length));
      for (final (i, payload) in payloads.indexed) {
        final before = asBefore(columns, payload, binary: true);
        expect(rows[i].keys, before.keys);
        before.forEach((name, value) => same(rows[i][name], value, name));
      }
    }
  });

  test('a TINYINT(1) is the number it holds, as in Laravel', () {
    for (final (flags, numbers) in [
      (0, [0, 1, 2, 127, -1, -128]),
      (unsigned, [0, 1, 2, 127, 200, 255]),
    ]) {
      final columns = columnsOf([
        description('flag', 1, length: 1, flags: flags),
      ]);
      for (final number in numbers) {
        for (final (payload, binary) in [
          (
            binaryRow([
              [number & 0xff],
            ]),
            true,
          ),
          (Uint8List.fromList(counted(utf8.encode('$number'))), false),
        ]) {
          for (final row in [
            asBefore(columns, payload, binary: binary),
            rowsOf(columns, [payload], binary: binary).single,
          ]) {
            expect(row, {'flag': number});
          }
        }
      }
    }
  });

  /// The columns of a `BIT(length)`. MariaDB marks an expression with the flag
  /// BINARY, MySQL does not.
  ResultColumns bit(int length, {bool marked = false}) => columnsOf([
    description(
      'bits',
      0x10,
      length: length,
      charset: 63,
      flags: unsigned | (marked ? 0x80 : 0),
    ),
  ]);

  /// That each way to read [bytes] in [columns] gives [value].
  void expectBit(ResultColumns columns, List<int> bytes, Object value) {
    for (final (payload, binary) in [
      (binaryRow([counted(bytes)]), true),
      (Uint8List.fromList(counted(bytes)), false),
    ]) {
      for (final row in [
        asBefore(columns, payload, binary: binary),
        rowsOf(columns, [payload], binary: binary).single,
      ]) {
        expect(row, {'bits': value}, reason: '$bytes');
      }
    }
  }

  test('a BIT is the number it holds, as in Laravel', () {
    for (final (length, bytes, number) in [
      (1, [0], 0),
      (1, [1], 1),
      (8, [255], 255),
      (12, [8, 1], 2049),
      (63, [0x7f, ...List.filled(7, 255)], 0x7fffffffffffffff),
      (64, List.filled(8, 255), BigInt.parse('18446744073709551615')),
      // Bits that are the codes of digits too.
      (6, ascii.encode('5'), 53),
      (16, ascii.encode('25'), 12853),
      (64, ascii.encode('11111111'), 0x3131313131313131),
    ]) {
      expectBit(bit(length), bytes, number);
    }
  });

  test('an expression over a BIT is its number, where a server sends that in '
      'digits', () {
    for (final (length, digits, number) in [
      // Never the bits of such a column.
      (1, '0', 0),
      (1, '1', 1),
      (5, '9', 9),
      (8, '12', 12),
      (8, '255', 255),
      (13, '42', 42),
      (16, '7', 7),
      (64, '9223372036854775807', 0x7fffffffffffffff),
      (64, '18446744073709551615', BigInt.parse('18446744073709551615')),
    ]) {
      expectBit(bit(length), ascii.encode(digits), number);
      expectBit(bit(length, marked: true), ascii.encode(digits), number);
    }
    // It could be both, and the mark says which.
    expectBit(bit(8, marked: true), ascii.encode('5'), 5);
    expectBit(bit(16, marked: true), ascii.encode('42'), 42);
    // MariaDB marks what a window function and a UNION ALL give, in bits.
    expectBit(bit(1, marked: true), [1], 1);
    expectBit(bit(16, marked: true), [1, 44], 300);
    expectBit(bit(16, marked: true), ascii.encode('07'), 0x3037);
    expectBit(bit(8, marked: true), [0x3a], 0x3a);
    // MySQL sends `IF(1, a, b)` with the bytes of a shorter one.
    expectBit(bit(16), [7], 7);
    // And it makes UTF-8 of them, 200 here: nobody's number.
    expectBit(bit(8), [0xc3, 0x88], [0xc3, 0x88]);
    expectBit(bit(8), ascii.encode('300'), ascii.encode('300'));
  });

  test('more digits than 64 bits have stay bytes, and are not reckoned', () {
    // As one number, a million digits take many seconds: the time grows with
    // the square of their count.
    final watch = Stopwatch()..start();
    for (final length in [21, 100000, 1000000]) {
      final digits = Uint8List(length)..fillRange(0, length, 0x39);
      for (final marked in [false, true]) {
        final plan = MySqlColumns.of(bit(64, marked: marked), binary: true);
        expect(
          plan.read(0, digits),
          isA<Uint8List>().having((v) => v.length, 'length', length),
        );
      }
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
  });

  test('a BIT is read by its own definition after another of its name', () {
    for (final (before, after, bytes, number) in [
      (bit(8), bit(16), [1, 44], 300),
      (bit(16), bit(16, marked: true), ascii.encode('42'), 42),
    ]) {
      for (final binary in [true, false]) {
        MySqlColumns.of(before, binary: binary);
        final plan = MySqlColumns.of(after, binary: binary, known: before);
        expect(plan.read(0, Uint8List.fromList(bytes)), number);
      }
    }
  });

  test('a second has the digits of its column, as in the text protocol', () {
    const tenth = [0xa0, 0x86, 0x01, 0]; // 100000
    for (final (digits, fraction, none) in [
      (0, '', ''),
      (1, '.1', '.0'),
      (3, '.100', '.000'),
      (6, '.100000', '.000000'),
    ]) {
      final columns = columnsOf([
        description('at', 0x0c, decimals: digits),
        description('stamp', 7, decimals: digits),
        description('clock', 0x0b, decimals: digits),
      ]);
      for (final (some, end) in [
        (digits > 0 ? tenth : const <int>[], fraction),
        (const <int>[], none),
      ]) {
        final day = counted([232, 7, 2, 29, 10, 20, 30, ...some]);
        final payload = binaryRow([
          day,
          day,
          counted([1, 1, 0, 0, 0, 2, 3, 4, ...some]),
        ]);
        for (final row in [
          asBefore(columns, payload, binary: true),
          rowsOf(columns, [payload], binary: true).single,
        ]) {
          expect(row, {
            'at': '2024-02-29 10:20:30$end',
            'stamp': '2024-02-29 10:20:30$end',
            'clock': '-26:03:04$end',
          });
        }
      }
    }
  });

  test('rows of the text protocol have the values they had', () {
    final values = <(Uint8List, List<String>)>[
      (description('bool', 1, length: 1), ['0', '1', '-1', '127']),
      (description('int', 3), ['0', '-5', '0007', '2147483647']),
      (
        description('big', 8, flags: unsigned),
        ['18446744073709551615', '9223372036854775807', '12'],
      ),
      (description('double', 5), ['1.5', '-0', '1e300', '3']),
      (
        description('date', 0x0a),
        ['2024-02-29', '2023-02-29', '0000-00-00', '2024-13-01', 'soon'],
      ),
      (
        description('datetime', 0x0c),
        [
          '2024-02-29 10:00:00',
          '0000-00-00 00:00:00',
          '2024-04-31 10:00:00.123456',
          '2024-04-30 10:00:00.123456',
        ],
      ),
      (description('time', 0x0b), ['-838:59:59', '10:00:00.5']),
      (description('text', 0xfd), ['', 'é', 'x' * 300]),
      (description('blob', 0xfc, charset: 63), ['', 'ab']),
      (description('json', 0xf5, charset: 63), ['{"a": 1}']),
      (description('decimal', 0xf6, charset: 63), ['1.10']),
    ];
    final columns = columnsOf([for (final (bytes, _) in values) bytes]);
    final payloads = [
      for (var i = 0; i < 60; i++)
        Uint8List.fromList([
          for (final (j, (_, texts)) in values.indexed)
            if ((i + j) % 6 == 5)
              0xfb
            else
              ...counted(utf8.encode(texts[(i + j) % texts.length])),
        ]),
    ];
    // Alone too: a date in another form sends all rows another way.
    for (final some in [
      payloads,
      for (final payload in payloads) [payload],
    ]) {
      final rows = rowsOf(columns, some, binary: false);
      for (final (i, payload) in some.indexed) {
        final before = asBefore(columns, payload, binary: false);
        before.forEach((name, value) => same(rows[i][name], value, name));
      }
    }
  });

  test('up to 64 KB is one buffer, more are lists', () {
    final columns = columnsOf([description('id', 8), description('s', 0xfd)]);
    final payload = binaryRow([
      [7, 0, 0, 0, 0, 0, 0, 0],
      counted(List.filled(1000, 0x61)),
    ]);
    for (final (count, isBuffer) in [(0, true), (64, true), (65, false)]) {
      final rows = rowsOf(columns, List.filled(count, payload), binary: true);
      expect(rows, isBuffer ? isA<ResultBuffer>() : isA<ColumnRows>());
      expect(rows, List.filled(count, {'id': 7, 's': 'a' * 1000}));
    }
  });

  test('a row that ends early is refused', () {
    final cells = [
      [7, 0, 0, 0, 0, 0, 0, 0],
      counted(utf8.encode('text')),
      counted([232, 7, 1, 1]),
      [1],
    ];
    final columns = columnsOf([
      description('id', 8),
      description('s', 0xfd),
      description('d', 0x0a),
      description('b', 1, length: 1, flags: unsigned),
    ]);
    final whole = binaryRow(cells);
    for (var length = 1; length < whole.length; length++) {
      expect(
        () => MySqlRows.collect(
          columns,
          null,
          binary: true,
        )!.add(whole, 0, length),
        throwsA(isA<MySQLProtocolException>()),
        reason: '$length',
      );
    }
    final text = Uint8List.fromList([...counted(utf8.encode('text')), 0xfb]);
    final two = columnsOf([description('s', 0xfd), description('id', 8)]);
    for (var length = 0; length < text.length; length++) {
      expect(
        () => MySqlRows.collect(two, null, binary: false)!.add(text, 0, length),
        throwsA(isA<MySQLProtocolException>()),
        reason: '$length',
      );
    }
  });

  test('the days of a date are those of the calendar', () {
    for (final year in [1900, 2000, 2023, 2024]) {
      for (var month = 0; month <= 13; month++) {
        for (var day = 0; day <= 32; day++) {
          final date = DateTime.utc(year, month, day);
          expect(
            MySqlColumns.isDay(year, month, day),
            date.year == year && date.month == month && date.day == day,
            reason: '$year-$month-$day',
          );
        }
      }
    }
  });

  group('The columns of a statement', () {
    final id = description('id', 8);
    final name = description('name', 0xfd);

    test('are the same object while the server describes them alike', () {
      final first = columnsOf([id, name]);
      expect(columnsOf([id, name], first), isSame(first));
      for (final other in [
        [id],
        [id, name, id],
        [name, id],
        [id, description('name', 0xfd, charset: 63)],
        [description('id', 8, flags: unsigned), name],
      ]) {
        final now = columnsOf(other, first);
        expect(now, isNot(isSame(first)));
        expect(
          [for (final column in now.packets) column.name],
          [
            for (final bytes in other) columnsOf([bytes]).packets.single.name,
          ],
        );
      }
    });

    test('keep their table in another database of the same form', () {
      final first = columnsOf([id, name]);
      final plan = MySqlColumns.of(first, binary: true);
      expect(MySqlColumns.of(first, binary: true), isSame(plan));
      final tenant = columnsOf([
        description('id', 8, schema: 'other'),
        name,
      ], first);
      expect(tenant, isNot(isSame(first)));
      expect(
        MySqlColumns.of(tenant, binary: true, known: first).table,
        isSame(plan.table),
      );
      final changed = columnsOf([
        description('id', 8, flags: unsigned),
        name,
      ], first);
      expect(
        MySqlColumns.of(changed, binary: true, known: first).table,
        isNot(isSame(plan.table)),
      );
      // In the text protocol both are text, and are not read alike.
      final days = columnsOf([description('at', 0x0a)]);
      final day = MySqlColumns.of(days, binary: false);
      final times = columnsOf([description('at', 0x0c)], days);
      final time = MySqlColumns.of(times, binary: false, known: days);
      expect(time.table, isNot(isSame(day.table)));
      expect(time.readers.single!('2024-01-01 10:00:00'), hasLength(19));
      // Nor a TIME of another number of digits, in either.
      final two = columnsOf([description('clock', 0x0b, decimals: 2)]);
      final clock = MySqlColumns.of(two, binary: true);
      expect(clock.read(0, '10:00:00.5'), '10:00:00.50');
      final three = columnsOf([description('clock', 0x0b, decimals: 3)], two);
      expect(
        MySqlColumns.of(three, binary: true, known: two).read(0, '10:00:00.5'),
        '10:00:00.500',
      );
      expect(
        MySqlColumns.of(first, binary: false).table,
        isNot(isSame(plan.table)),
      );
    });

    test('of one name twice are left to the maps', () {
      final twice = columnsOf([id, id]);
      expect(MySqlRows.collect(twice, null, binary: true), isNull);
    });
  });
}

Matcher isSame(Object? value) =>
    predicate((other) => identical(other, value), 'is the same object');
