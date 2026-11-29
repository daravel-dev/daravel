import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/case_folding.dart';
import 'package:test/test.dart';

/// `distinct:ignore_case` against Laravel itself:
/// `fixtures/laravel_distinct_case_folding.json` was written by
/// `tool/validation/laravel_distinct_case_folding.php` with the Validator
/// of Laravel 13.44.1 (the tag) on PHP 8.4.28 with its bundled PCRE2 10.44,
/// and Daravel must report the same items for each of its 2 247 rows
/// (1 560 + 32 + 600 + 55). That release decides an item that is a string
/// in `validateDistinct` with
///
/// ```php
/// return empty(preg_grep('/^'.preg_quote($value, '/').'$/iu', $data));
/// ```
///
/// where `$data` are the other values (`getDistinctValuesToCompare`), each
/// cast to a string. The unreleased `13.x` branch writes the comparison
/// with `preg_match`; it was not run. What was measured is this one
/// release with this one PCRE2: a PHP built with a newer PCRE2 can fold
/// more (see the last mixed rows).
///
/// A fold row is `[status, code point, [folded code points], indexes with
/// an error]`: one per entry of Unicode 15.0's `CaseFolding.txt`, the code
/// point and its folding as the two items. Laravel takes them for the same
/// text for every entry of status C and S (simple folding), and for none
/// of status F (full folding: the sharp s and `ss`) or T (Turkic: the
/// dotless i). A named row is `[label, items, indexes with an error]`, the
/// items as lists of code points: PCRE's `$` also matches before a last
/// line feed, so `a` is reported next to `a` and a line feed, and the
/// item with the line feed is not. A list row is `[items, indexes with an
/// error]` for two to six items drawn from such texts: Laravel compares an
/// item with a few candidates of its group and not with every other item,
/// and the answer must be the same for more than two items. A mixed row is
/// `[label, items, indexes with an error under distinct:ignore_case, the
/// same under distinct:strict,ignore_case]`, the items as JSON values:
/// a string next to a number, a bool or null (only an item that is a
/// string is compared by the expression; any other by `==`, or `===` with
/// `strict`), other line ends after the text (none counts), characters the
/// expression must quote, folding inside longer strings, and pairs that
/// must not fold: among them six that only Unicode 15.1 or 16 folds, which
/// PCRE2 10.44 (Unicode 15.0) does not.
///
/// The last test needs no golden: it holds the generated table
/// (`case_folding.g.dart`) to `tool/validation/CaseFolding-15.0.0.txt` for
/// every code point, the ones the file does not list too.
void main() {
  final golden = jsonDecode(
    File('test/validation/fixtures/laravel_distinct_case_folding.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final folds = (golden['folds']! as List<Object?>).cast<List<Object?>>();
  final named = (golden['named']! as List<Object?>).cast<List<Object?>>();
  final lists = (golden['lists']! as List<Object?>).cast<List<Object?>>();
  final mixed = (golden['mixed']! as List<Object?>).cast<List<Object?>>();

  List<int> ints(Object? list) => (list! as List<Object?>).cast<int>();

  String hex(Iterable<int> points) => [
    for (final point in points)
      'U+${point.toRadixString(16).toUpperCase().padLeft(4, '0')}',
  ].join(' ');

  // The indexes of the items with an error, as the golden lists them.
  Future<List<int>> failing(String rule, List<Object?> items) async {
    final errors = await Validator({'items': items}, {'items.*': rule}).run();
    return [for (final key in errors.keys) int.parse(key.substring(6))]..sort();
  }

  Future<List<int>> duplicates(List<String> items) =>
      failing('distinct:ignore_case', items);

  void expectNone(List<String> mismatches, int rows) => expect(
    mismatches,
    isEmpty,
    reason:
        '${mismatches.length} of $rows rows differ; the first ten:\n'
        '${mismatches.take(10).join('\n')}',
  );

  test('the golden is from Laravel 13, with every row', () {
    expect(golden['laravel'], startsWith('13.'));
    // The pairs of Unicode 15.1 and 16 among the mixed rows are no
    // duplicates for this PCRE2; a newer one answers for a newer table.
    expect(golden['pcre'], startsWith('10.44'));
    expect(folds, hasLength(1560));
    expect(named, hasLength(32));
    expect(lists, hasLength(600));
    expect(mixed, hasLength(55));
    // The floats were written as floats (`1.0`, not `1`).
    final kinds = {
      for (final row in mixed)
        for (final item in row[1]! as List<Object?>) item.runtimeType,
    };
    expect(kinds, containsAll(<Type>[String, int, double, bool, Null]));
    expect(
      mixed.where((row) => ints(row[2]).isNotEmpty),
      hasLength(36),
      reason: 'mixed rows with a duplicate under ignore_case',
    );
    expect(
      lists.where((row) => ints(row[1]).isNotEmpty),
      hasLength(287),
      reason: 'lists with a duplicate',
    );
    final byStatus = <String, int>{};
    for (final row in folds) {
      final status = row[0]! as String;
      byStatus[status] = (byStatus[status] ?? 0) + 1;
      // Simple folding and nothing else.
      expect(
        ints(row[3]),
        status == 'C' || status == 'S' ? [0, 1] : isEmpty,
        reason: '$status ${hex([row[1]! as int])}',
      );
    }
    expect(byStatus, {'C': 1426, 'S': 28, 'F': 104, 'T': 2});
  });

  for (final status in ['C', 'S', 'F', 'T']) {
    test('a code point and its folding of status $status', () async {
      final rows = folds.where((row) => row[0] == status).toList();
      final mismatches = <String>[];
      for (final row in rows) {
        final point = row[1]! as int;
        final folded = ints(row[2]);
        final expected = ints(row[3]);
        final actual = await duplicates([
          String.fromCharCode(point),
          String.fromCharCodes(folded),
        ]);
        if ('$actual' != '$expected') {
          mismatches.add(
            '${hex([point])} and ${hex(folded)}: '
            'Laravel $expected, Daravel $actual',
          );
        }
      }
      expectNone(mismatches, rows.length);
    });
  }

  test('a last line feed, the Turkish i and other named pairs', () async {
    final mismatches = <String>[];
    for (final row in named) {
      final items = [for (final item in row[1]! as List<Object?>) ints(item)];
      final expected = ints(row[2]);
      final actual = await duplicates([
        for (final item in items) String.fromCharCodes(item),
      ]);
      if ('$actual' != '$expected') {
        mismatches.add(
          '${row[0]} (${items.map(hex).join(' | ')}): '
          'Laravel $expected, Daravel $actual',
        );
      }
    }
    expectNone(mismatches, named.length);
  });

  test('lists of two to six items', () async {
    final mismatches = <String>[];
    for (final row in lists) {
      final items = [for (final item in row[0]! as List<Object?>) ints(item)];
      final expected = ints(row[1]);
      final actual = await duplicates([
        for (final item in items) String.fromCharCodes(item),
      ]);
      if ('$actual' != '$expected') {
        mismatches.add(
          '${items.map(hex).join(' | ')}: '
          'Laravel $expected, Daravel $actual',
        );
      }
    }
    expectNone(mismatches, lists.length);
  });

  test(
    'values that are not strings, other line ends, longer strings',
    () async {
      final mismatches = <String>[];
      for (final row in mixed) {
        final items = row[1]! as List<Object?>;
        for (final (rule, expected) in [
          ('distinct:ignore_case', ints(row[2])),
          ('distinct:strict,ignore_case', ints(row[3])),
        ]) {
          final actual = await failing(rule, items);
          if ('$actual' != '$expected') {
            mismatches.add(
              '${row[0]} ${jsonEncode(items)} under $rule: '
              'Laravel $expected, Daravel $actual',
            );
          }
        }
      }
      // Each row under both rules.
      expectNone(mismatches, 2 * mixed.length);
    },
  );

  test('the folding table is the Unicode file, for every code point', () {
    // Simple folding: the entries of status C and S.
    final simple = <int, int>{};
    for (final line in File(
      '../../tool/validation/CaseFolding-15.0.0.txt',
    ).readAsLinesSync()) {
      final fields = line.split('#').first.split(';');
      if (fields.length < 3) {
        continue;
      }
      final status = fields[1].trim();
      if (status == 'C' || status == 'S') {
        simple[int.parse(fields[0].trim(), radix: 16)] = int.parse(
          fields[2].trim(),
          radix: 16,
        );
      }
    }
    expect(simple, hasLength(1426 + 28));

    final mismatches = <String>[];
    var points = 0;
    for (var point = 0; point <= 0x10FFFF; point++) {
      if (point >= 0xD800 && point <= 0xDFFF) {
        continue;
      }
      points++;
      // A code point the file does not list stays what it is.
      final expected = simple[point] ?? point;
      final actual = tryCaseFold(String.fromCharCode(point));
      if (actual != String.fromCharCode(expected)) {
        mismatches.add(
          '${hex([point])}: the file ${hex([expected])}, the table '
          '${actual == null ? 'null' : hex(actual.runes)}',
        );
      }
    }
    expect(points, 0x110000 - 0x800);
    // The same wherever the letter stands in a text, and next to itself.
    for (final MapEntry(key: point, value: expected) in simple.entries) {
      final from = String.fromCharCode(point);
      final to = String.fromCharCode(expected);
      final actual = tryCaseFold('a${from}Z$from$from');
      if (actual != 'a${to}z$to$to') {
        mismatches.add(
          '${hex([point])} inside a text: the file ${hex([expected])}, the '
          'table ${actual == null ? 'null' : hex(actual.runes)}',
        );
      }
    }
    expectNone(mismatches, points + simple.length);
    // A surrogate on its own is no text and has no folding.
    expect(tryCaseFold(String.fromCharCode(0xD800)), isNull);
    expect(tryCaseFold('a${String.fromCharCode(0xDC00)}'), isNull);
  });
}
