import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// One row of `fixtures/laravel_dependent_others.json`.
typedef _Row = ({
  String rule,
  String parameter,
  Map<String, Object?> data,
  bool boolean,
  Map<String, List<String>> errors,
  List<String>? validated,
});

/// `accepted_if`, `declined_if`, `prohibited_if`, `missing_if`,
/// `present_if`, `exclude_if` and their `unless` forms against Laravel
/// itself: each row of `fixtures/laravel_dependent_others.json` was run
/// through `Validator::make` in Laravel 13.44.1 / PHP 8.4.28 by
/// `tool/validation/laravel_dependent_others.php`, and Daravel must report
/// the same attributes with the same messages and validate the same keys.
/// The test reads the file and needs no PHP.
void main() {
  final golden = jsonDecode(
    File('test/validation/fixtures/laravel_dependent_others.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final rows = [
    for (final row in (golden['rows']! as List<Object?>).cast<List<Object?>>())
      (
        rule: row[0]! as String,
        parameter: row[1]! as String,
        data: row[2]! as Map<String, Object?>,
        boolean: row[3]! as bool,
        errors: {
          for (final MapEntry(:key, :value)
              in (row[4]! as Map<String, Object?>).entries)
            key: (value! as List<Object?>).cast<String>(),
        },
        validated: (row[5] as List<Object?>?)?.cast<String>(),
      ),
  ];

  // Daravel's `boolean` passes the strings 'true' and 'false' and the
  // double 1.0, and Laravel's does not (ADR-030), so Laravel's answer for
  // these rows starts with an error on `b` that Daravel never has. Each is
  // compared with Laravel's answer for the value Daravel reads it as.
  Object? readAs(_Row row) => switch (row.data['b']) {
    'true' => true,
    'false' => false,
    final double value => value.toInt(),
    _ => null,
  };
  bool lenient(_Row row) => row.boolean && readAs(row) != null;

  Future<({Map<String, List<String>> errors, List<String>? validated})> run(
    _Row row,
  ) async {
    final validator = Validator(row.data, {
      'x':
          '${row.rule}:b,${row.parameter}'
          '${row.rule.startsWith('exclude_') ? '|string' : ''}',
      if (row.boolean) 'b': 'boolean',
    });
    final errors = await validator.run();
    return (
      errors: errors,
      validated: errors.isEmpty
          ? validator.validated().toMap().keys.toList()
          : null,
    );
  }

  String show(_Row row) =>
      '${row.rule}:b,${row.parameter} with ${jsonEncode(row.data)}'
      '${row.boolean ? ' and boolean on b' : ''}';

  test('the golden is from Laravel 13 and holds every rule', () {
    expect(golden['laravel'], startsWith('13.'));
    expect(rows, hasLength(3350));
    expect(
      {for (final row in rows) row.rule},
      {
        'accepted_if',
        'declined_if',
        'prohibited_if',
        'prohibited_unless',
        'missing_if',
        'missing_unless',
        'present_if',
        'present_unless',
        'exclude_if',
        'exclude_unless',
      },
    );
    expect(rows.where(lenient), hasLength(120));
  });

  for (final rule in {for (final row in rows) row.rule}) {
    test('$rule: as Laravel on every row', () async {
      final different = <String>[];
      var compared = 0;
      for (final row in rows) {
        if (row.rule != rule || lenient(row)) {
          continue;
        }
        compared++;
        final actual = await run(row);
        if (jsonEncode(actual.errors) != jsonEncode(row.errors) ||
            jsonEncode(actual.validated) != jsonEncode(row.validated)) {
          different.add(
            '${show(row)}\n'
            '  Laravel: ${jsonEncode(row.errors)} ${row.validated}\n'
            '  Daravel: ${jsonEncode(actual.errors)} ${actual.validated}',
          );
        }
      }
      expect(compared, 323);
      expect(different, isEmpty, reason: different.take(10).join('\n'));
    });
  }

  test("under a boolean rule the strings 'true' and 'false' and the double "
      '1.0 are read as that rule reads them (ADR-030)', () async {
    final different = <String>[];
    for (final row in rows.where(lenient)) {
      // Laravel's answer for the value the input is read as.
      final read = readAs(row);
      final named = rows.singleWhere(
        (other) =>
            other.boolean &&
            other.rule == row.rule &&
            other.parameter == row.parameter &&
            other.data['b'] is! double &&
            other.data['b'] == read,
      );
      final actual = await run(row);
      if (jsonEncode(actual.errors) != jsonEncode(named.errors) ||
          jsonEncode(actual.validated) != jsonEncode(named.validated)) {
        different.add(
          '${show(row)}\n'
          '  Laravel for ${named.data['b']}: ${jsonEncode(named.errors)}\n'
          '  Daravel: ${jsonEncode(actual.errors)}',
        );
      }
    }
    expect(different, isEmpty, reason: different.take(10).join('\n'));
  });
}
