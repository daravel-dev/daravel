// Workbooks for the reader's tests, built with xls_builder.dart.
import 'dart:convert';
import 'dart:typed_data';

import 'xls_builder.dart';

/// The shared strings of [sample], in order.
const List<String> sampleStrings = [
  'alpha',
  'βeta',
  'abcdefghij',
  'runs',
  'next',
  'ünïcode',
];

/// The SST of [sampleStrings], split into CONTINUE records: inside the
/// characters of `abcdefghij` (going on in two bytes each), inside the
/// formatting runs of `runs`, between strings before `next`, and inside
/// `ünïcode` (going on in one byte each).
List<int> sampleSst() {
  final s0 = sstString('alpha');
  final s1 = sstString('βeta');
  final s2Head = [...le(10, 2), 0, ...latin1.encode('abcd')];
  final s2Rest = chars('efghij', wide: true);
  final s3 = sstString('runs', runs: 2, extension: 3);
  final s4 = sstString('next');
  final s5Head = [...le(7, 2), 1, ...chars('ünï', wide: true)];
  final s5Rest = latin1.encode('code');
  final data = [
    ...le(sampleStrings.length, 4),
    ...le(sampleStrings.length, 4),
    ...s0,
    ...s1,
    ...s2Head,
    ...s2Rest,
    ...s3,
    ...s4,
    ...s5Head,
    ...s5Rest,
  ];
  // Offsets into data (8 bytes of counts first).
  var at = 8 + s0.length + s1.length + s2Head.length;
  final inS2 = at;
  at += s2Rest.length;
  // Inside the runs of s3: its header (2 + 1 + 2 + 4), 4 characters, then
  // one run of four bytes.
  final inRuns = at + 9 + 4 + 4;
  at += s3.length;
  final beforeS4 = at;
  at += s4.length + s5Head.length;
  final inS5 = at;
  return splitRecords(0x00FC, data, [
    (inS2, 1),
    (inRuns, null),
    (beforeS4, null),
    (inS5, 0),
  ]);
}

/// What [sampleSheet] holds, as the reader gives it: row number, cells.
const List<(int, List<Object?>)> sampleRows = [
  (1, ['alpha', 'βeta', 'abcdefghij', 'runs', 'next', 'ünïcode']),
  (2, ['inline Ω', 1.5, 2, 12.34, 0.5, -7]),
  (3, [1, 2, 3, true, false, '#DIV/0!']),
  (4, [6, 'computed', true, '#N/A', '', 1e300, false]),
  (6, [null, null, 'after a gap']),
  // A row of blank cells only, of each kind.
  (9, []),
  (10, []),
  (11, []),
];

/// The records of the sheet whose rows are [sampleRows], with a chart's
/// substream inside it.
List<Uint8List> sampleSheet() => [
  rowRecord(0),
  for (var i = 0; i < sampleStrings.length; i++) labelSst(0, i, i),
  label(1, 0, 'inline Ω'),
  number(1, 1, 1.5),
  rk(1, 2, (2 << 2) | 2),
  rk(1, 3, (1234 << 2) | 3),
  // 0.5: the high 32 bits of its double, 0x3FE00000.
  rk(1, 4, 0x3FE00000),
  rk(1, 5, ((-7 << 2) | 2) & 0xFFFFFFFF),
  mulRk(2, 0, [(1 << 2) | 2, (2 << 2) | 2, (3 << 2) | 2]),
  boolErr(2, 3, 1),
  boolErr(2, 4, 0),
  boolErr(2, 5, 0x07, error: true),
  formula(3, 0, float64(6)),
  formula(3, 1, specialResult(0)),
  shrFmla(3, 1),
  stringRecord('computed'),
  formula(3, 2, specialResult(1, 1)),
  formula(3, 3, specialResult(2, 0x2A)),
  formula(3, 4, specialResult(3)),
  number(3, 5, 1e300),
  formula(3, 6, specialResult(1)),
  // A chart embedded in the sheet: its records are not the sheet's.
  bofRecord(0x20),
  number(0, 0, 99),
  eofRecord(),
  blank(5, 0),
  label(5, 2, 'after a gap'),
  blank(8, 1),
  mulBlank(9, 0, 3),
  rowRecord(10),
];

/// A workbook with [sampleSheet] as `Data`, a chart sheet, a hidden
/// worksheet and a macro sheet; [shift] and [padTo] as [xlsFile] takes
/// them.
Uint8List sample({int shift = 9, int padTo = 0}) => xlsFile(
  [
    ('Data', 0, sampleSheet()),
    ('Chart1', 2, const []),
    ('Hidden', 0, [label(0, 0, 'hidden but read')]),
    ('Macro1', 1, const []),
  ],
  sst: sampleSst(),
  hidden: const [2],
  shift: shift,
  padTo: padTo,
);
