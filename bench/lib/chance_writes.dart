import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'chance.dart';
import 'chance_queries.dart';
import 'chance_tables.dart';

/// Writes by chance: `{'kind': 'write', 'steps': [{'do': 'create', 'on':
/// 'vaults', ...}], 'look': {'vaults': 'select ...'}}`, at [now] and in a
/// transaction that is rolled back. Compared are what each step gives, and
/// then the rows as the database holds them, read as text.
final class WritesByChance implements Chance {
  static final DateTime now = DateTime.utc(2026, 5, 5, 10, 20, 30);

  /// The next id of every table is 41 on both sides.
  @override
  List<String> before(Case one, String driver) => [
    for (final table in _touched(one))
      if (table != 'post_tag')
        if (driver == 'pgsql')
          "select setval('${table}_id_seq', 40)"
        else if (driver != 'sqlite')
          'alter table $table auto_increment = 41',
  ];

  static Set<String> _touched(Case one) => {
    for (final step in one['steps']! as List) (step as Map)['on'] as String,
  };

  static const _casts = <String, List<Object?>>{
    'flag': [true, false, 1, 0, '1', '0', null],
    'hits': [5, '5', 0, -3, null, '07', 5.0],
    'price': [1.5, '2.345', 3, '10', 0, null, -0.005, 99.995, '1.005'],
    'day': ['2026-01-15', '2026-03-04 10:30:00', null, '2024-02-29'],
    'at': [
      '2026-01-15 10:30:00', '2026-01-15', null, //
      '2026-01-15 10:30',
    ],
    'options': [
      {'a': 1, 'b': null},
      <Object?>[],
      ['x', 'é/'],
      null,
      {
        'deep': {
          'list': [1, 2.5, true],
        },
      },
    ],
    'secret': [
      {'pin': 1234, 'é': '/'},
      ['x'],
      null,
      <Object?>[],
    ],
    'level': ['low', 'high', null, 'mid'],
  };

  Map<String, Object?> _values(Random random, String table) => switch (table) {
    'vaults' => {
      for (final MapEntry(:key, :value)
          in random.some<MapEntry<String, List<Object?>>>(
            _casts.entries.toList(),
            random.from(1, 4),
          ))
        // An enum that is none is an error that says all.
        key: random.one(
          key == 'level' && random.chance(90) ? value.sublist(0, 3) : value,
        ),
    },
    'users' => {
      for (final key in random.some(const [
        'name', 'age', 'score', 'active', 'born', 'meta', //
      ], random.from(1, 3)))
        key: switch (key) {
          'name' => random.one(ChanceTable.words),
          'age' => random.one(const [3, '4', null]),
          'score' => random.one(_casts['price']!),
          'active' => random.one(const [true, false, 1, '0']),
          'born' => random.one(_casts['day']!),
          _ => random.one(_casts['options']!),
        },
    },
    'posts' => {
      for (final key in random.some(const [
        'title', 'views', 'rating', 'published_at', 'user_id', 'meta', //
      ], random.from(1, 3)))
        key: switch (key) {
          'title' => random.one(ChanceTable.words),
          'views' => random.one(const [3, '4', null]),
          'rating' => random.one(const [1.5, '2.5', null, 0.5]),
          'published_at' => random.one(_casts['at']!),
          'user_id' => random.one(const [1, 2, null, '3']),
          _ => random.one(_casts['options']!),
        },
    },
    _ => {
      'name': random.one(ChanceTable.words),
      if (random.nextBool()) 'weight': random.one(const [3, null, '4']),
    },
  };

  static const _numbers = {
    'users': 'age',
    'posts': 'views',
    'tags': 'weight',
    'vaults': 'hits',
  };

  Map<String, Object?> _match(Random random, String table) => switch (table) {
    'vaults' => {
      'code': random.one(const ['v1', 'v2', 'new', 'v40']),
    },
    'users' => {
      'email': random.one(const [
        'u1@example.com', 'u2@example.com', 'u3@example.com', 'new@x.id', //
      ]),
    },
    'posts' => {
      'title': random.one(const ['abc', 'none', 'new']),
      if (random.nextBool()) 'views': random.one(const [1, 2, null]),
    },
    _ => {
      'name': random.one(const ['abc', 'ABC', 'é', 'new']),
    },
  };

  Map<String, Object?> _step(Random random) {
    final table = random.one(const [
      'vaults', 'vaults', 'vaults', 'users', 'posts', 'posts', 'tags', //
    ]);
    final id = random.one(const [1, 2, 3, 4, 5, 9, 40, 99]);
    final doing = random.one(const [
      'create', 'create', 'update', 'update', 'update', 'firstOrCreate', //
      'updateOrCreate', 'upsert', 'increment', 'decrement', 'touch',
      'delete', 'restore', 'forceDelete', 'bulkUpdate', 'bulkIncrement', //
      'bulkDelete', 'sync', 'sync', 'syncWithoutDetaching', 'attach',
      'detach', 'toggle', 'updateExistingPivot', //
    ]);
    switch (doing) {
      case 'create':
        return {
          'do': doing,
          'on': table,
          'values': {
            ..._values(random, table),
            if (table == 'users') 'active': random.nextBool(),
          },
        };
      case 'update':
        return {
          'do': doing,
          'on': table,
          'id': id,
          'values': _values(random, table),
        };
      case 'firstOrCreate' || 'updateOrCreate':
        return {
          'do': doing,
          'on': table,
          'match': _match(random, table),
          'values': {
            ..._values(random, table),
            if (table == 'users') 'active': random.nextBool(),
          },
        };
      case 'upsert':
        final hits = random.nextInt(9);
        return {
          'do': doing,
          'on': 'vaults',
          'rows': [
            for (final code in random.some(const [
              'v1', 'v2', 'new', 'v3', 'newer', //
            ], random.from(1, 3)))
              {'code': code, 'hits': hits, 'level': 'low'},
          ],
          'by': ['code'],
          'update': random.one(const [
            ['hits'],
            ['hits', 'level'],
            null,
          ]),
        };
      case 'increment' || 'decrement':
        return {
          'do': doing,
          'on': table,
          'id': id,
          'column': _numbers[table],
          'by': random.one(const [1, 2, 10]),
          'values': random.chance(30)
              ? _values(random, table)
              : <String, Object?>{},
        };
      case 'touch' || 'delete' || 'forceDelete':
        return {'do': doing, 'on': table, 'id': id};
      case 'restore':
        return {
          'do': doing,
          'on': random.one(const ['users', 'posts']),
          'id': id,
        };
      case 'bulkUpdate':
        final on = random.one(const ['users', 'posts', 'tags']);
        return {
          'do': doing,
          'on': on,
          'where': [
            [
              'where',
              _numbers[on],
              random.one(const ['=', '<', '>']),
              3,
            ],
          ],
          'values': {
            _numbers[on]!: random.one(const [0, null, 7]),
            on == 'posts' ? 'title' : 'name': random.one(ChanceTable.words),
          },
        };
      case 'bulkIncrement':
        return {
          'do': doing,
          'on': table,
          'where': [
            ['where', 'id', '<', random.from(1, 9)],
          ],
          'column': _numbers[table],
          'by': random.one(const [1, 5]),
        };
      case 'bulkDelete':
        return {
          'do': doing,
          'on': table,
          'where': [
            [
              'where',
              _numbers[table],
              random.one(const ['=', '<']),
              3,
            ],
          ],
        };
      case 'updateExistingPivot':
        return {
          'do': doing,
          'on': 'post_tag',
          'from': random.one(const ['posts', 'tags']),
          'id': random.from(1, 8),
          'ids': random.from(1, 8),
          'pivot': {'level': random.nextInt(5)},
        };
      default:
        final ids = random.some(const [
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
        ], random.nextInt(5));
        return {
          'do': doing,
          'on': 'post_tag',
          'from': random.one(const ['posts', 'tags']),
          'id': random.from(1, 8),
          'ids': switch (random.nextInt(4)) {
            0 when doing != 'detach' => {
              for (final id in ids)
                '$id': {if (random.chance(70)) 'level': random.nextInt(5)},
            },
            1 => [for (final id in ids) '$id'],
            2 when doing == 'detach' => null,
            _ => ids,
          },
        };
    }
  }

  @override
  Case make(Random random) {
    while (true) {
      final made = _looking({
        'kind': 'write',
        'steps': [for (var i = random.from(1, 4); i > 0; i--) _step(random)],
      });
      if (isFair(made)) {
        return made;
      }
    }
  }

  /// [one] with what reads its tables afterwards.
  static Case _looking(Case one) => {
    ...one,
    'look': {for (final table in _touched(one)) table: _columns[table]},
  };

  static const _columns = {
    'vaults':
        'id, code, flag, hits, price, day, at, options, level, '
        'created_at, updated_at',
    'users':
        'id, name, email, age, score, active, meta, born, created_at, '
        'updated_at, deleted_at',
    'posts':
        'id, user_id, title, views, rating, published_at, meta, created_at, '
        'updated_at, deleted_at',
    'tags': 'id, name, weight',
    'post_tag': 'post_id, tag_id, level, note, created_at, updated_at',
  };

  @override
  bool isFair(Case one) {
    // orm.md: `Cast.date` stores the day alone, so another hour of the same
    // one changes nothing. In Laravel it does.
    final withHour = [
      for (final step in one['steps']! as List)
        if ((step as Map)['values'] case final Map<Object?, Object?> values)
          for (final key in const ['day', 'born'])
            if ('${values[key]}'.contains(' '))
              '${step['on']} ${step['id']} $key ${values[key]}',
    ];
    if (withHour.toSet().length < withHour.length) {
      return false;
    }
    for (final step in one['steps']! as List) {
      if ((step as Map)['ids'] case final Map<Object?, Object?> ids) {
        // JSON has one empty object, and PHP makes a list of it.
        if (ids.isEmpty) {
          return false;
        }
        // One INSERT of rows with other columns each: Laravel throws.
        if (step['do'] != 'sync' &&
            {for (final pivot in ids.values) '${(pivot! as Map).keys}'}.length >
                1) {
          return false;
        }
      }
    }
    return true;
  }

  // ---------------------------------------------------------------- Daravel

  static ModelQuery<Model> _query(String table) => table == 'vaults'
      ? ChanceVault.definition.query()
      : QueriesByChance.modelQuery(table);

  @override
  Future<Object?> answer(Case one) async {
    Clock.travelTo(now);
    Map<String, Object?>? said;
    try {
      await DB.transaction<void>(() async {
        final gave = <Object?>[];
        final dialect = (await DB.connection()).dialect.name;
        for (final step in one['steps']! as List) {
          gave.add(jsonDecode(jsonEncode(await _done((step as Map).cast()))));
        }
        said = {
          'gave': gave,
          'rows': {
            for (final MapEntry(:key, :value)
                in (one['look']! as Map<String, Object?>).entries)
              key: [
                for (final row in await DB.select(
                  textOf(key, '$value', dialect),
                ))
                  row,
              ],
          },
        };
        throw const _Undo();
      });
    } on _Undo {
      return said;
    } finally {
      Clock.restore();
    }
    return said;
  }

  /// [columns] of [table], each as text.
  static String textOf(String table, String columns, String driver) {
    final type = driver.startsWith('m') ? 'char' : 'text';
    return 'select ${[for (final column in columns.split(', ')) 'cast($column as $type) as $column'].join(', ')} '
        'from $table order by ${table == 'post_tag' ? '1, 2, 3, 4' : 'id'}';
  }

  static Future<Object?> _done(Map<String, Object?> step) async {
    final on = step['on']! as String;
    final values = step['values'] as Map<String, Object?>? ?? const {};
    final id = step['id'];
    switch (step['do']) {
      case 'create':
        return _query(on).create(values);
      case 'firstOrCreate':
        final match = step['match']! as Map<String, Object?>;
        return _query(on).firstOrCreate(match, values);
      case 'updateOrCreate':
        final match = step['match']! as Map<String, Object?>;
        return _query(on).updateOrCreate(match, values);
      case 'upsert':
        await DB.table(on).upsert(
          (step['rows']! as List).cast<Map<String, Object?>>(),
          const ['code'],
          (step['update'] as List?)?.cast<String>(),
        );
        return null;
      case 'bulkUpdate':
        return _where(_query(on), step).update(values);
      case 'bulkIncrement':
        return _where(
          _query(on),
          step,
        ).increment(step['column']!, step['by']! as num);
      case 'bulkDelete':
        return _where(_query(on), step).delete();
    }
    if (on == 'post_tag') {
      final parent = await QueriesByChance.modelQuery(step['from']! as String)
          .find(id!);
      if (parent == null) {
        return null;
      }
      final relation = step['from'] == 'posts' ? 'tags' : 'posts';
      final ids = _keyed(step['ids']);
      switch (step['do']) {
        case 'attach':
          await parent.attach(relation, ids!);
          return null;
        case 'detach':
          return parent.detach(relation, ids);
        case 'sync':
          return parent.sync(relation, ids!);
        case 'syncWithoutDetaching':
          return parent.syncWithoutDetaching(relation, ids!);
        case 'toggle':
          return parent.toggle(relation, ids!);
        default:
          return parent.updateExistingPivot(
            relation,
            ids!,
            step['pivot']! as Map<String, Object?>,
          );
      }
    }
    final query = _query(on);
    final model =
        await (step['do'] == 'restore' ? (query..withTrashed()) : query).find(
          id!,
        );
    if (model == null) {
      return null;
    }
    final gave = switch (step['do']) {
      'update' => await model.update(values),
      'increment' => await model.increment(
        step['column']! as String,
        step['by']! as num,
        values,
      ),
      'decrement' => await model.decrement(
        step['column']! as String,
        step['by']! as num,
        values,
      ),
      'touch' => await model.touch(),
      'delete' => await model.delete(),
      'forceDelete' => await model.forceDelete(),
      'restore' => await model.restore(),
      final other => throw StateError('No step: $other'),
    };
    return {
      'gave': gave,
      'model': model,
      'changed': model.getChanges().keys.toList()..sort(),
    };
  }

  /// A PHP array has the key 1 for what JSON calls "1".
  static Object? _keyed(Object? ids) => ids is Map<String, Object?>
      ? {
          for (final MapEntry(:key, :value) in ids.entries)
            int.parse(key): (value! as Map).cast<String, Object?>(),
        }
      : ids;

  static ModelQuery<Model> _where(
    ModelQuery<Model> query,
    Map<String, Object?> step,
  ) {
    for (final one in step['where']! as List) {
      QueriesByChance.onModel(query, one as List<Object?>);
    }
    return query;
  }

  // ------------------------------------------------------------- comparing

  @override
  String? difference(Case one, Object? laravel, Object? daravel) {
    if (laravel is! Map || daravel is! Map) {
      return 'no answer';
    }
    final threw = laravel.containsKey('throws');
    if (threw != daravel.containsKey('throws')) {
      return threw ? 'Laravel throws' : 'Daravel throws';
    }
    if (threw) {
      return null;
    }
    final steps = one['steps']! as List;
    for (var i = 0; i < steps.length; i++) {
      if (!sameJson(
        _given((laravel['gave'] as List)[i]),
        _given(asPhp((daravel['gave'] as List)[i])),
      )) {
        return 'what ${(steps[i] as Map)['do']} gives';
      }
    }
    for (final MapEntry(key: table, value: rows)
        in (laravel['rows'] as Map).entries) {
      final ours = (daravel['rows'] as Map)[table] as List;
      if (ours.length != (rows as List).length) {
        return 'the number of rows of $table';
      }
      for (final (i, row) in rows.indexed) {
        for (final MapEntry(key: column, :value) in (row as Map).entries) {
          final mine = (ours[i] as Map)[column];
          if (!_sameCell('$column', value, mine)) {
            return 'the column $table.$column';
          }
        }
      }
    }
    return null;
  }

  /// [gave] without what orm.md says is another way: Laravel's `increment()`
  /// leaves `updated_at` of the model as it was, and its `detached` keeps the
  /// keys of the rows before. No order is asked of those rows either.
  static Object? _given(Object? gave) => switch (gave) {
    {'model': final Map<Object?, Object?> model, 'gave': final int _} => {
      ...gave,
      'model': {...model}..remove('updated_at'),
      'changed': [
        for (final name in gave['changed']! as List)
          if (name != 'updated_at') name,
      ],
    },
    {'detached': final Object detached} => {
      ...gave,
      'detached': [
        ...(detached is Map ? detached.values : detached as List)
            .cast<Object>(),
      ]..sort((a, b) => '$a'.compareTo('$b')),
    },
    _ => gave,
  };

  /// JSON is compared decoded, and orm.md says that a day is stored without a
  /// time, and that a cast applies when a value is set: Laravel writes `1.005`
  /// as it is to a column that takes it.
  static bool _sameCell(String column, Object? laravel, Object? daravel) {
    if (laravel == null || daravel == null) {
      return laravel == daravel;
    }
    final theirs = '$laravel', ours = '$daravel';
    return switch (column) {
      'options' ||
      'meta' => sameJson(asPhp(jsonDecode(theirs)), asPhp(jsonDecode(ours))),
      'day' || 'born' =>
        theirs.substring(0, 10) == ours.substring(0, min(10, ours.length)),
      'price' ||
      'score' => (num.parse(theirs) - num.parse(ours)).abs() <= 0.005 + 1e-9,
      'at' => ours.startsWith(
        theirs.replaceFirst('T', ' ').replaceFirst('Z', ''),
      ),
      _ => theirs == ours,
    };
  }

  @override
  Iterable<Case> smaller(Case one) sync* {
    final steps = (one['steps']! as List).cast<Map<String, Object?>>();
    for (var i = 0; steps.length > 1 && i < steps.length; i++) {
      yield _looking({
        ...one,
        'steps': [...steps]..removeAt(i),
      });
    }
    for (final (i, step) in steps.indexed) {
      for (final part in const ['values', 'match', 'ids', 'rows', 'pivot']) {
        final of = step[part];
        if (of is Map<String, Object?>) {
          for (final key in of.keys) {
            if (key == 'active' || part == 'match' && of.length == 1) {
              continue;
            }
            yield {
              ...one,
              'steps': [...steps]
                ..[i] = {
                  ...step,
                  part: {...of}..remove(key),
                },
            };
          }
        } else if (of is List<Object?> && of.length > 1) {
          for (var j = 0; j < of.length; j++) {
            yield {
              ...one,
              'steps': [...steps]
                ..[i] = {
                  ...step,
                  part: [...of]..removeAt(j),
                },
            };
          }
        }
      }
    }
  }

  @override
  String family(Case one) => [
    for (final step in (one['steps']! as List).cast<Map<String, Object?>>())
      '${step['do']} ${step['on']}'
          '${step['values'] is Map ? '(${(step['values']! as Map).keys.join(',')})' : ''}',
  ].join(', ');
}

final class _Undo implements Exception {
  const _Undo();
}
