import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// A model of a generated definition ([JsonGraphs]).
final class GraphModel extends Model {
  GraphModel(this.modelDefinition);

  @override
  final ModelDefinition<GraphModel> modelDefinition;
}

/// One with a `toJson` of its own.
final class OwnJsonModel extends GraphModel {
  OwnJsonModel(super.modelDefinition);

  @override
  Map<String, Object?> toJson() => {'own': true, ...super.toJson()};
}

/// One with a `getAttr` of its own.
final class OwnReadModel extends GraphModel {
  OwnReadModel(super.modelDefinition);

  @override
  R getAttr<R>(String key) {
    final value = super.getAttr<Object?>(key);
    return (value is int ? value % 1000 : value) as R;
  }
}

enum GraphState { open, closed }

/// An enum with a JSON form.
enum GraphLevel implements JsonSerializable {
  low,
  high;

  @override
  Map<String, Object?> toJson() => {'level': name};
}

/// Models, relations and values made from a seed: the same graph for the
/// same seed, however often it is made.
final class JsonGraphs {
  JsonGraphs(int seed, {this.plain = false}) : _random = Random(seed);

  /// Whether every model has to write itself: no class with a `toJson` or
  /// `getAttr` of its own, no two members of one name, nothing that fails.
  final bool plain;

  final Random _random;

  /// How often code was asked that answers differently the next time, or
  /// changes its model.
  int get calls => _calls;
  int _calls = 0;

  static const _names = [
    'id', 'name', 'body', 'price', 'active', 'born_on', 'seen_at', //
    'created_at', 'updated_at', 'deleted_at', 'author', 'parent_model', //
    'pivot', 'état', 'quo"te', 'back\\slash', 'tab\t', '名前', '😀', '', //
    'a_rather_long_column_name_that_takes_more_than_one_word', 'late',
  ];
  static const _relationNames = [
    'author', 'parentModel', 'comments', 'pivot', 'name', 'URLParts', //
    'parent_model',
  ];

  bool _one(int of) => _random.nextInt(of) == 0;
  T _pick<T>(List<T> values) => values[_random.nextInt(values.length)];

  List<T> _some<T>(List<T> values, int most) =>
      ([...values]..shuffle(_random)).take(_random.nextInt(most + 1)).toList();

  /// What a driver, or code, can put into an attribute.
  Object? value() => switch (_random.nextInt(34)) {
    0 || 1 => null,
    2 => '',
    3 => 'plain text',
    4 => 'Grüße, 世界 😀 \u2028 é',
    5 => 'quote " back \\ slash / tab \t nul \u0000 del \u007f esc \u001b',
    6 => 'lone \ud800 surrogate \udc00',
    7 => 'x' * _random.nextInt(300),
    8 => '2026-02-28 23:59:59',
    9 => '2026-02-28',
    10 => '2024-02-29T01:02:03.${_pick(['1', '12', '123456', '1234567'])}',
    11 => _pick([
      '2026-02-29 00:00:00', '0000-00-00 00:00:00', '0000-00-00', //
      '2026-13-01', '2026-01-01 24:00:00', '2026-01-01 10:00', //
      '2026-01-01 10:00:00+07', '2026-01-01 10:00:00.', 'infinity', //
      '9999-12-31 23:59:59.999999', '0001-01-01', '2026/01/01', '1', '0', //
      'true', '12.50', '-7', '1e3', '{"a":[1,2]}', '[1.5,2]', 'open', 'low',
    ]),
    12 => _random.nextInt(100) - 50,
    13 => _pick([0, 1, -1, 1 << 53, (1 << 53) + 1, 9223372036854775807]),
    14 => -9223372036854775808,
    15 => 1767225600,
    16 => _pick([0.0, -0.0, 1.5, -12.75, 1e21, 1.7e308, 5e-324, 100.0]),
    17 => !plain && _one(8) ? _pick([double.nan, double.infinity]) : 0.1,
    18 => true,
    19 => false,
    20 => DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7),
    21 => DateTime.utc(_random.nextInt(9999) + 1, 12, 31, 23, 59, 59, 999, 999),
    22 => DateTime.fromMicrosecondsSinceEpoch(
      _random.nextInt(1 << 31) * 1000003 - (1 << 50),
    ),
    23 => DateTime.utc(_pick([-1, 0, 10000, 123456]), 1, 1),
    24 || 25 => DatabaseDateTime(
      DateTime.utc(2026, 1 + _random.nextInt(12), 5, 6, 7, 8, 9),
      '2026-05-05 06:07:08.009',
    ),
    26 => Uint8List.fromList([1, 2, 255]),
    27 => [1, 'two', null, 3.5, DateTime.utc(2026)],
    28 => {'a': 1, 'b': DateTime.utc(2026), 'c': GraphState.open},
    29 => <String, Object?>{},
    30 => GraphState.closed,
    31 => GraphLevel.high,
    32 => !plain && _one(6) ? BigInt.parse('18446744073709551615') : 7,
    _ => !plain && _one(10) ? Object() : 'open',
  };

  Cast _cast() => switch (_random.nextInt(18)) {
    0 || 1 => Cast.integer,
    2 => Cast.decimal,
    3 => Cast.decimalString(2),
    4 => Cast.boolean,
    5 => Cast.string,
    6 || 7 || 8 => Cast.dateTime,
    9 || 10 => Cast.date,
    11 => Cast.json,
    12 => Cast.dateTimeFormat('d/m/Y H:i'),
    13 => Cast.dateTimeIn('Asia/Jakarta'),
    14 => Cast.enumeration(GraphState.values),
    15 => Cast.enumeration(GraphLevel.values),
    // One that gives another value each time it is asked.
    16 => Cast.custom<Object>(
      get: (raw) => raw is String ? '$raw ${_calls++}' : raw,
      set: (value) => value,
    ),
    _ => Cast.dateIn('Asia/Jakarta', format: 'd.m.Y'),
  };

  AccessorFn<GraphModel> _accessor(bool throws) => switch (_random.nextInt(9)) {
    0 => (_) => 'computed',
    1 => (_) => _calls++,
    2 => (_) => DateTime.utc(2026, 7),
    3 => (model) => model.attributes['name'],
    4 => (model) {
      model.setAttr('late', 'set by an accessor ${_calls++}');
      return 1;
    },
    5 => (model) {
      _calls++;
      model.setAttr('seen_at', '2020-01-01 00:00:00');
      return 2;
    },
    6 => (model) {
      _calls++;
      model.append(['appended_late']);
      return 3;
    },
    7 => (_) => {'nested': GraphLevel.low, 'at': DateTime.utc(2026)},
    _ => (_) => throws ? throw StateError('accessor') : null,
  };

  /// A definition with [columns].
  ModelDefinition<GraphModel> definition(List<String> columns) {
    final kind = plain ? 2 : _random.nextInt(20);
    late final ModelDefinition<GraphModel> made;
    return made = ModelDefinition<GraphModel>(
      table: 'graphs',
      factory: () => switch (kind) {
        0 => OwnJsonModel(made),
        1 => OwnReadModel(made),
        _ => GraphModel(made),
      },
      guarded: const [],
      casts: {
        for (final name in columns)
          if (_one(2))
            // Those that take any value there is.
            name: plain ? _pick([.string, .boolean]) : _cast(),
      },
      accessors: plain
          ? {
              for (final name in _some(columns, 2))
                if (_one(4)) name: (_) => 'computed',
            }
          : _one(4)
          ? {
              for (final name in _some([...columns, 'extra'], 2))
                name: _accessor(_one(4)),
              'appended_late': (_) => 'late',
            }
          : const {},
      appends: !plain && _one(6)
          ? _some([...columns, 'extra', 'author'], 2)
          : const [],
      hidden: _one(4) ? _some([...columns, ..._relationNames], 3) : const [],
      visible: _one(6) ? _some([...columns, ..._relationNames], 6) : const [],
      timestamps: !_one(4),
      softDeletes: _one(3),
      snakeAttributes: _pick([null, null, true, false]),
    );
  }

  /// Models of one definition, with what [depth] more levels relate to them.
  /// [hydrate] makes them from the rows.
  List<GraphModel> models(
    int count,
    int depth,
    List<GraphModel> Function(
      ModelDefinition<GraphModel> definition,
      List<String> names,
      List<List<Object?>> rows,
    )
    hydrate,
  ) {
    final names = _some(_names, 8);
    final made = definition(names);
    // Most columns hold values of one kind.
    final samples = [for (final _ in names) value()];
    final models = hydrate(made, names, [
      for (var i = 0; i < count; i++)
        [for (final sample in samples) _one(3) ? value() : sample],
    ]);
    final related = depth == 0
        ? const <GraphModel>[]
        : this.models(1 + _random.nextInt(3), depth - 1, hydrate);
    final relations = plain
        ? _some(const ['owner', 'replies', 'likedBy'], 3)
        : _some(_relationNames, _one(4) ? 3 : 1);
    for (final model in models) {
      if (depth > 0) {
        for (final name in relations) {
          model.setRelation(name, switch (_random.nextInt(9)) {
            0 => null,
            1 => ModelCollection<GraphModel>(const []),
            2 || 3 => ModelCollection<GraphModel>(related),
            4 => <GraphModel>[...related],
            5 => {'of': related.first},
            _ => _pick(related),
          });
        }
      }
      if (!plain && _one(12)) {
        model.pivot = {'role': 'x', 'at': DateTime.utc(2026), 'n': value()};
      }
      if (names.isNotEmpty && _one(10)) {
        try {
          model.setAttr(_pick(names), _one(2) ? null : 'changed');
        } on Object {
          // A cast that does not take it.
        }
      }
      if (_one(12)) {
        model.makeHidden([_pick(_names), _pick(_relationNames)]);
      }
      if (_one(12)) {
        model.makeVisible([_pick(_names), _pick(_relationNames)]);
      }
      if (!plain && _one(20)) {
        model.append(['extra_append', if (names.isNotEmpty) _pick(names)]);
      }
    }
    if (!plain && _one(60) && related.isNotEmpty) {
      related.first.setRelation('author', models.first);
      models.first.setRelation('author', related.first);
    }
    return models;
  }

  /// What a handler may answer with around [models].
  Object? answer(List<GraphModel> models) => switch (_random.nextInt(6)) {
    0 => models.first,
    1 => models,
    2 => ModelCollection<GraphModel>(models),
    3 => {'data': models, 'first': models.first, 'at': DateTime.utc(2026)},
    4 => LengthAwarePaginator<GraphModel>(
      items: models,
      total: 95,
      perPage: 10,
      currentPage: 1 + _random.nextInt(9),
      path: _pick(['/', 'http://x.test/a', '/a?b=1']),
      query: _pick([
        const {},
        const {'q': 'a b/é', 'page': '9', 'z': '&'},
      ]),
    ).toJson(),
    _ => [
      {'model': models.last, 'n': 1.5},
      models.first,
      models.first,
    ],
  };
}
