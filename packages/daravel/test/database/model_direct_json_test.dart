import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:daravel/src/http/json_utf8_writer.dart';
import 'package:test/test.dart';

import '../support/json_graphs.dart';
import '../support/wire_rows.dart';

/// How the rows of a result reach the models, and how the same models are
/// made of maps, whose `toJson` is what the answer is held to. Each is made
/// for one graph, as it draws from the seed.
enum _Rows {
  maps,
  cells,
  bytes;

  _Hydrate read(int seed) => switch (this) {
    maps => _ofMaps,
    cells => (definition, names, rows) => definition.hydrateAll(
      ColumnRows(names, rows),
    ),
    bytes => _wire(seed, (definition, wire) => definition.hydrateAll(wire)),
  };

  _Hydrate reference(int seed) => this == bytes
      ? _wire(
          seed,
          (definition, wire) => _ofMaps(definition, wire.columns.names, [
            for (var i = 0; i < wire.length; i++) wire.values(i),
          ]),
        )
      : _ofMaps;

  static _Hydrate _wire(
    int seed,
    List<GraphModel> Function(
      ModelDefinition<GraphModel> definition,
      ResultBuffer wire,
    )
    hydrate,
  ) {
    final random = Random(seed);
    return (definition, names, rows) =>
        hydrate(definition, wireRows(random, names, rows.length));
  }

  static List<GraphModel> _ofMaps(
    ModelDefinition<GraphModel> definition,
    List<String> names,
    List<List<Object?>> rows,
  ) => [
    for (final row in rows)
      definition.hydrate(Map<String, Object?>.fromIterables(names, row)),
  ];
}

typedef _Hydrate = List<GraphModel> Function(
  ModelDefinition<GraphModel> definition,
  List<String> names,
  List<List<Object?>> rows,
);

/// The graph of [seed]: [count] models, and what relates to them.
(JsonGraphs, Object?) _graph(
  int seed,
  _Hydrate hydrate, {
  required bool plain,
  required int count,
}) {
  final graphs = JsonGraphs(seed, plain: plain);
  final models = graphs.models(count, seed % 4, hydrate);
  // Many are all in the answer.
  return (graphs, count > 4 ? {'data': models} : graphs.answer(models));
}

/// What [write] gives for the graph, or how it fails: null for a failure
/// where code of the application changes what it answers the next time, as a
/// model that fails is written a second time, by its `toJson`.
String? _outcome((JsonGraphs, Object?) graph, String Function(Object?) write) {
  final (graphs, value) = graph;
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

/// `dart:convert` over the maps of `toJson`: what the answers were before a
/// model could write itself.
String _before(Object? value) =>
    utf8.decode(utf8.encode(Response.encodeJson(value)));

String _response(Object? value) =>
    utf8.decode((Response.json(value).body as BytesBody).bytes);

bool _isJson(String outcome) => outcome.startsWith(RegExp(r'[\[{]'));

final JsonModelTally _tally = JsonModelTally.instance;

/// Holds `Response.json` to [_before] for the graph of [seed], and gives how
/// long the answer is, or null when there is nothing to compare. A plain
/// graph that can be answered has to be written by the models alone.
int? _check(int seed, _Rows rows, {required bool plain, required int count}) {
  final expected = _outcome(
    _graph(seed, rows.reference(seed), plain: plain, count: count),
    _before,
  );
  if (expected == null) {
    return null;
  }
  final graph = _graph(seed, rows.read(seed), plain: plain, count: count);
  _tally.clear();
  final actual = _outcome(graph, _response);
  if (_tally.failed > 0 && graph.$1.calls > 0) {
    // Relations that lead back to a model are ended by its `toJson`, which
    // the writer turns to: the code of the application ran once more.
    return null;
  }
  if (actual != expected) {
    var at = 0;
    while (at < actual!.length &&
        at < expected.length &&
        actual[at] == expected[at]) {
      at++;
    }
    String part(String text) =>
        jsonEncode(text.substring(max(0, at - 40), min(text.length, at + 40)));
    throw StateError(
      '$rows, seed $seed, plain $plain, at $at of ${expected.length}: '
      '${part(actual)}, not ${part(expected)}',
    );
  }
  if (plain && _isJson(expected)) {
    if (_tally.direct == 0 || _tally.left != 0 || _tally.failed != 0) {
      throw StateError(
        '$rows, seed $seed: ${_tally.direct} models wrote themselves, '
        '${_tally.left} did not, ${_tally.failed} failures',
      );
    }
  }
  return expected.length;
}

void main() {
  for (final rows in _Rows.values) {
    group('models of ${rows.name}', () {
      test('write the bytes of their toJson, whatever is in them', () {
        const seeds = 15000;
        var skipped = 0, direct = 0, left = 0, failed = 0;
        for (var seed = 0; seed < seeds; seed++) {
          // A buffer that grows here and there, inside a string among them.
          startJsonUtf8BufferWith(1 + seed % 331);
          if (_check(seed, rows, plain: false, count: 1 + seed % 4) == null) {
            skipped++;
            continue;
          }
          direct += _tally.direct;
          left += _tally.left;
          failed += _tally.failed;
        }
        // Every way is among them, and most models write themselves.
        expect(skipped, lessThan(seeds ~/ 10));
        expect(failed, greaterThan(seeds ~/ 100));
        expect(left, greaterThan(seeds ~/ 100));
        expect(direct, greaterThan(2 * left));
      });

      test('are written by themselves where nothing speaks against it', () {
        var answered = 0;
        for (var seed = 0; seed < 5000; seed++) {
          startJsonUtf8BufferWith(1 + seed % 331);
          _check(seed, rows, plain: true, count: 1 + seed % 4);
          if (_tally.failed == 0) {
            answered++;
          }
        }
        // A reply can hold numbers JSON has no form for.
        expect(answered, rows == _Rows.bytes ? greaterThan(4000) : 5000);
      });

      test('grow the buffer of a new isolate', () async {
        final lengths = <int>[];
        for (var seed = 0; seed < 60; seed++) {
          final length = await Isolate.run(
            () => _check(
              seed,
              rows,
              plain: seed % 4 != 0,
              count: 100 + 97 * (seed % 10),
            ),
          );
          lengths.add(length ?? 0);
        }
        // Each began with 16 KB.
        expect(
          lengths.where((length) => length > 4 * 16 * 1024).length,
          greaterThan(15),
          reason: '${lengths..sort()}',
        );
      });
    });
  }

  group('a model', () {
    ModelDefinition<GraphModel> notes({
      Map<String, Object? Function(Model model)> accessors = const {},
      GraphModel Function(ModelDefinition<GraphModel> definition)? make,
    }) {
      late final ModelDefinition<GraphModel> definition;
      return definition = ModelDefinition<GraphModel>(
        table: 'notes',
        factory: () => (make ?? GraphModel.new)(definition),
        casts: {'at': Cast.dateTime, 'big': Cast.integer},
        accessors: accessors,
        guarded: const [],
      );
    }

    List<int>? itself(Model model) =>
        encodeModelJson(model, Response.jsonValue);
    const row = {'id': 1, 'body': 'a"b', 'at': '2026-01-02 03:04:05'};

    test('writes itself: the fallback is not what the tests compare', () {
      final model = notes().hydrate({...row});
      expect(
        utf8.decode(itself(model)!),
        r'{"id":1,"body":"a\"b","at":"2026-01-02T03:04:05.000000Z"}',
      );
      model.setRelation('parent', notes().hydrate({...row}));
      expect(itself(model), isNotNull);
      expect(
        itself(notes(accessors: {'body': (_) => 'x'}).hydrate({...row})), //
        isNotNull,
      );
    });

    test('with a toJson or getAttr of its own does not', () {
      for (final make in [OwnJsonModel.new, OwnReadModel.new]) {
        expect(itself(notes(make: make).hydrate({...row})), isNull);
      }
    });

    test('is right with more names than are kept, and keeps no more', () {
      _tally.clear();
      final definition = notes();
      for (var i = 0; i < 2500; i++) {
        final model = definition.hydrate({'field_$i': i, ...row});
        model
          ..setRelation('rel_$i', null)
          ..append(['extra_$i']);
        expect(
          utf8.decode(itself(model)!),
          Response.encodeJson(model.toJson()),
        );
      }
      expect(_tally.names, 1000);
    });

    test('changed after it was read, whose accessor adds an attribute, '
        'is answered', () {
      final model = notes(
        accessors: {
          'body': (model) {
            model.setAttr('seen', true);
            return 'x';
          },
        },
      ).hydrate({...row})..setAttr('id', 2);
      final body = Response.json(model).body as BytesBody;
      expect(jsonDecode(utf8.decode(body.bytes)), {
        'id': 2,
        'body': 'x',
        'at': '2026-01-02T03:04:05.000000Z',
        'seen': true,
      });
    });

    test('is written by the casts and accessors its definition has now', () {
      final casts = <String, Cast>{'id': Cast.integer, 'n': Cast.integer};
      late final ModelDefinition<GraphModel> definition;
      definition = ModelDefinition<GraphModel>(
        table: 'notes',
        factory: () => GraphModel(definition),
        casts: casts,
        accessors: {'body': (_) => 'x'},
        guarded: const [],
      );
      Object? written() {
        final model = definition.hydrate({'id': 1, 'n': 7, 'body': 'b'});
        final json = jsonDecode(utf8.decode(itself(model)!));
        expect(json, jsonDecode(Response.encodeJson(model.toJson())));
        return json;
      }

      expect(written(), {'id': 1, 'n': 7, 'body': 'x'});
      casts['n'] = Cast.string;
      expect(written(), {'id': 1, 'n': '7', 'body': 'x'});
      // As many as before, under another name.
      casts
        ..remove('n')
        ..['body'] = Cast.string;
      expect(written(), {'id': 1, 'n': 7, 'body': 'x'});
      casts
        ..remove('body')
        ..['n'] = Cast.integer;
      expect(written(), {'id': 1, 'n': 7, 'body': 'x'});
      definition.accessors
        ..clear()
        ..['n'] = (_) => 'y';
      expect(written(), {'id': 1, 'n': 'y', 'body': 'b'});
    });

    test('with one relation has each name once, whatever is appended, and '
        'reads it as often as toJson does', () {
      var calls = 0;
      Object? read(Model _) => 'appended ${calls++}';
      final definition = notes(accessors: {'parent': read, 'body': read});
      for (final name in ['parent', 'body']) {
        (String, int) answer(String Function(Object?) write) {
          calls = 0;
          final model = definition.hydrate({...row})
            ..append([name])
            ..setRelation('parent', notes().hydrate({'id': 7}));
          return (write(model), calls);
        }

        final (text, times) = answer(_response);
        expect((text, times), answer(_before));
        expect('"$name":'.allMatches(text), hasLength(1));
      }
    });

    test('whose accessor loads another relation has what it has then', () {
      Model model() => notes(
        accessors: {
          'body': (model) {
            model
              ..setRelation('parent', notes().hydrate({'id': 8}))
              ..setRelation('next', null);
            return 'x';
          },
        },
      ).hydrate({...row})..setRelation('parent', notes().hydrate({'id': 7}));
      final written = jsonDecode(utf8.decode(itself(model())!));
      expect(written, jsonDecode(Response.encodeJson(model().toJson())));
      expect(written, containsPair('parent', {'id': 8}));
      expect(written, containsPair('next', null));
    });

    test('whose accessor changes relations that somebody else holds, or '
        'gives it the first one, has what it has then', () {
      for (final hasOne in [true, false]) {
        final held = <Map<String, Object?>>[];
        Model model() {
          final model = notes(
            accessors: {
              'body': (model) {
                model
                  ..setRelation('parent', null)
                  ..setRelation('next', notes().hydrate({'id': 8}));
                return 'x';
              },
            },
          ).hydrate({...row});
          if (hasOne) {
            model.setRelation('parent', notes().hydrate({'id': 7}));
            held.add(model.relations);
          }
          return model;
        }

        final reason = hasOne ? 'relations was read' : 'it had none';
        final written = jsonDecode(utf8.decode(itself(model())!));
        expect(
          written,
          jsonDecode(Response.encodeJson(model().toJson())),
          reason: reason,
        );
        expect(written, containsPair('parent', null), reason: reason);
        expect(written, containsPair('next', {'id': 8}), reason: reason);
      }
    });
  });
}
