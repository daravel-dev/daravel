import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/http/json_utf8_writer.dart';
import 'package:test/test.dart';

import '../support/json_graphs.dart';

/// The models of rows read by position, which write themselves.
List<GraphModel> _byPosition(
  ModelDefinition<GraphModel> definition,
  List<String> names,
  List<List<Object?>> rows,
) => definition.hydrateAll(ColumnRows(names, rows));

/// The models of rows given as maps.
List<GraphModel> _byName(
  ModelDefinition<GraphModel> definition,
  List<String> names,
  List<List<Object?>> rows,
) => [
  for (final row in rows)
    definition.hydrate(Map<String, Object?>.fromIterables(names, row)),
];

/// What [write] gives for the graph of [seed], or how it fails: null for a
/// failure where code of the application changes what it answers the next
/// time, as a model that fails is written a second time, by its `toJson`.
String? _outcome(int seed, _Hydrate hydrate, String Function(Object?) write) {
  final graphs = JsonGraphs(seed);
  final value = graphs.answer(graphs.models(1 + seed % 4, seed % 4, hydrate));
  try {
    return write(value);
  } on Object catch (error) {
    return graphs.calls > 0
        ? null
        : switch (error) {
            JsonUnsupportedObjectError() =>
              '$error ${error.cause} ${error.partialResult}',
            StackOverflowError() => 'StackOverflowError',
            _ => '${error.runtimeType}: $error',
          };
  }
}

typedef _Hydrate = List<GraphModel> Function(
  ModelDefinition<GraphModel> definition,
  List<String> names,
  List<List<Object?>> rows,
);

void main() {
  // `dart:convert` over the maps of `toJson` is what the answers were
  // before a model could write itself.
  String before(Object? value) =>
      utf8.decode(utf8.encode(Response.encodeJson(value)));
  String direct(Object? value) =>
      utf8.decode(encodeJsonUtf8(value, Response.jsonValue));

  test('models write the bytes of their toJson, whatever is in them', () {
    var failed = 0;
    const seeds = 20000;
    for (var seed = 0; seed < seeds; seed++) {
      final expected = _outcome(seed, _byName, before);
      if (expected == null) {
        failed++;
        continue;
      }
      expect(
        _outcome(seed, _byPosition, direct),
        expected,
        reason: 'seed $seed, rows by position',
      );
      expect(
        _outcome(seed, _byName, direct),
        expected,
        reason: 'seed $seed, rows as maps',
      );
      if (!expected.startsWith(RegExp(r'[\[{]'))) {
        failed++;
      }
    }
    // Graphs that fail are among them, and are not most of them.
    expect(failed, inInclusiveRange(seeds ~/ 100, seeds ~/ 2));
  });
}
