import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'chance.dart';
import 'chance_tables.dart';

/// A step of a query: the name of Laravel's method, then its arguments. A
/// closure is `{'steps': [...]}`, another query `{'table': ..., 'steps':
/// [...]}`, and raw SQL `{'raw': ...}`.
typedef Step = List<Object?>;

/// Queries by chance: `{'kind': 'query', 'from': 'posts', 'as': 'model' or
/// 'table', 'steps': [...], 'end': ['paginate', 5, 2]}`. Compared are the
/// answers as JSON; rows without an order as a set.
final class QueriesByChance implements Chance {
  static const _operators = ['=', '<', '>', '<=', '>=', '<>', '!='];

  @override
  List<String> before(Case one, String driver) => const [];

  @override
  Case make(Random random) {
    while (true) {
      final made = _any(random);
      if (isFair(made)) {
        return made;
      }
    }
  }

  Case _any(Random random) {
    final shape = random.nextInt(100);
    return shape < 68
        ? _ofModels(random)
        : shape < 78
        ? _plain(random)
        : shape < 88
        ? _grouped(random)
        : shape < 94
        ? _united(random)
        : _joined(random);
  }

  Case _case(String from, String as, List<Step> steps, Step end) => {
    'kind': 'query',
    'from': from,
    'as': as,
    'steps': steps,
    'end': end,
  };

  Case _ofModels(Random random) {
    final from = random.one(const [
      'users',
      'posts',
      'posts',
      'comments',
      'tags',
    ]);
    final table = ChanceTable.all[from]!;
    final steps = <Step>[
      for (var i = random.from(1, 5); i > 0; i--)
        random.chance(60)
            ? _where(random, from, 0)
            : _ofRelations(random, from, 0),
    ];
    if ((from == 'users' || from == 'posts') && random.chance(25)) {
      steps.insert(random.nextInt(steps.length + 1), [
        random.one(const ['withTrashed', 'onlyTrashed']),
      ]);
    }
    if (random.chance(15)) {
      steps.add([
        'when',
        random.nextBool(),
        {
          'steps': [_where(random, from, 1)],
        },
        {
          'steps': [_where(random, from, 1)],
        },
      ]);
    }
    if (random.chance(12)) {
      // Without its cast, a fraction or JSON is what the driver of each side
      // makes of it.
      final aliased = [
        for (final MapEntry(:key, :value) in table.columns.entries)
          if (value != Holds.fraction && value != Holds.json) key,
      ];
      steps.add([
        'select',
        [
          'id',
          if (table.columns.containsKey('user_id')) 'user_id',
          '${random.one(aliased)} as other',
          '$from.${random.one(table.columns.keys.toList())}',
        ],
      ]);
    }
    if (random.chance(45)) {
      steps.add(_order(random, from));
    }
    return _case(from, 'model', steps, _end(random, from, steps));
  }

  /// The rows as the database has them: dates, decimals and booleans without a
  /// cast. What a driver makes of JSON and of a double is another matter
  /// (database.md, "JSON columns").
  Case _plain(Random random) {
    final from = random.one(const ['users', 'posts', 'comments', 'tags']);
    final steps = <Step>[
      for (var i = random.from(0, 4); i > 0; i--) _where(random, from, 0),
      [
        'select',
        [
          for (final MapEntry(:key, :value)
              in ChanceTable.all[from]!.columns.entries)
            if (value != Holds.json && key != 'rating') key,
        ],
      ],
      if (random.chance(40)) _order(random, from),
    ];
    final end = _end(random, from, steps);
    for (final step in steps) {
      if (step case ['select', ['rating']]) {
        step[1] = ['id']; // Nor a double in the select that [_end] adds.
      }
    }
    return _case(from, 'table', steps, end.first == 'chunk' ? ['get'] : end);
  }

  Step _order(Random random, String from) {
    final columns = ChanceTable.all[from]!.columns;
    final ordered = [
      for (final MapEntry(:key, :value) in columns.entries)
        if (value != Holds.json) key,
    ];
    return switch (random.nextInt(5)) {
      0 when columns.containsKey('created_at') => [
        random.one(const ['latest', 'oldest']),
      ],
      1 => ['orderByDesc', random.one(ordered)],
      2 when columns.containsKey('meta') => ['orderBy', 'meta->lang'],
      _ => [
        'orderBy',
        random.one(ordered),
        random.one(const ['asc', 'desc']),
      ],
    };
  }

  /// How it ends, with the order and the limit that this asks for in [steps].
  Step _end(Random random, String from, List<Step> steps) {
    final columns = ChanceTable.all[from]!.columns;
    final plain = [
      for (final MapEntry(:key, :value) in columns.entries)
        if (value != Holds.json) key,
    ];
    final numbers = [
      for (final MapEntry(:key, :value) in columns.entries)
        if (value == Holds.number || value == Holds.fraction) key,
    ];
    // Of a column with a cast, `pluck` gives what the database holds.
    final held = [
      for (final MapEntry(:key, :value) in columns.entries)
        if (const {Holds.id, Holds.number, Holds.text}.contains(value)) key,
    ];
    void inOrder() => steps.add(['orderBy', '$from.id']);
    void limited() {
      if (random.chance(25)) {
        inOrder();
        steps.add(['limit', random.from(0, 12)]);
        if (random.chance(50)) {
          steps.add(['offset', random.from(0, 6)]);
        }
      }
    }

    switch (random.nextInt(16)) {
      case 0:
        inOrder();
        return ['first'];
      case 1:
        limited();
        return ['count'];
      case 2:
        return [
          random.one(const ['sum', 'avg', 'min', 'max']),
          random.one(numbers),
        ];
      case 3:
        limited();
        return [
          random.one(const ['exists', 'doesntExist']),
        ];
      case 4:
        if (random.chance(60)) {
          inOrder();
        }
        return ['pluck', random.one(held), if (random.chance(30)) 'id'];
      case 5:
        inOrder();
        return ['value', random.one(held)];
      case 6 || 7:
        inOrder();
        return ['paginate', random.from(1, 9), random.from(1, 4)];
      case 8:
        inOrder();
        return ['simplePaginate', random.from(1, 9), random.from(1, 4)];
      case 9 || 10:
        // A column that may be null is none for a cursor, as in Laravel.
        steps.removeWhere(
          (step) =>
              '${step.first}'.startsWith('orderBy') ||
              step.first == 'latest' ||
              step.first == 'oldest',
        );
        if (random.chance(40) && columns.containsKey('created_at')) {
          steps.add([
            'orderBy',
            'created_at',
            random.one(const ['asc', 'desc']),
          ]);
        }
        steps.add([
          'orderBy',
          'id',
          random.one(const ['asc', 'desc']),
        ]);
        return ['cursorPaginate', random.from(1, 9)];
      case 11:
        inOrder();
        return ['chunk', random.from(1, 15)];
      case 12:
        steps.add([
          'select',
          [random.one(plain)],
        ]);
        steps.add(['distinct']);
        return [
          random.one(const ['get', 'get', 'count']),
        ];
      default:
        limited();
        if (random.chance(40)) {
          inOrder();
        }
        return ['get'];
    }
  }

  Object? _valueFor(Random random, Holds holds) => switch (holds) {
    Holds.id ||
    Holds.number => random.one(const [0, 1, 2, 3, 5, 7, 12, '5', '1']),
    Holds.fraction => random.one(const [0, 1.5, 2.5, 7.5, 3, '2.5', 9.75]),
    Holds.text => random.one(ChanceTable.words.whereType<String>().toList()),
    Holds.truth => random.one(const [true, false, 1, 0]),
    Holds.day => random.one(ChanceTable.times).substring(0, 10),
    Holds.time => random.one(ChanceTable.times),
    Holds.json => 'id',
  };

  Step _where(Random random, String from, int depth, {String prefix = ''}) {
    final columns = ChanceTable.all[from]!.columns;
    final or = random.chance(25);
    String name(String and) =>
        or ? 'or${and[0].toUpperCase()}${and.substring(1)}' : and;
    final MapEntry(key: bare, value: holds) = random
        .one<MapEntry<String, Holds>>(columns.entries.toList());
    final column = '$prefix$bare';
    if (holds == Holds.json) {
      return _whereJson(random, column, name);
    }
    final value = _valueFor(random, holds);
    switch (random.nextInt(22)) {
      case 0 || 1 when depth < 2:
        return [
          name(random.one(const ['where', 'where', 'whereNot'])),
          {
            'steps': [
              for (var i = random.from(1, 3); i > 0; i--)
                _where(random, from, depth + 1, prefix: prefix),
            ],
          },
        ];
      case 2 || 3:
        final list = [
          for (var i = random.from(0, 4); i > 0; i--)
            random.chance(12) ? null : _valueFor(random, holds),
        ];
        return [
          name(random.one(const ['whereIn', 'whereNotIn'])),
          column,
          list,
        ];
      case 4 || 5:
        return [
          name(random.one(const ['whereNull', 'whereNotNull'])),
          column,
        ];
      case 6 || 7:
        final other = _valueFor(random, holds);
        return [
          name(random.one(const ['whereBetween', 'whereNotBetween'])),
          column,
          [value, other],
        ];
      case 8:
        final same = [
          for (final MapEntry(:key, value: kind) in columns.entries)
            if (kind == holds) '$prefix$key',
        ];
        return [
          name('whereColumn'),
          column,
          random.one(_operators),
          random.one(same),
        ];
      case 9 || 10 || 11 when holds == Holds.time || holds == Holds.day:
        final date = random.one(ChanceTable.times);
        return switch (random.nextInt(4)) {
          0 => [
            name('whereYear'),
            column,
            random.one(_operators),
            int.parse(date.substring(0, 4)),
          ],
          1 => [name('whereMonth'), column, int.parse(date.substring(5, 7))],
          2 => [name('whereDay'), column, int.parse(date.substring(8, 10))],
          _ => [
            name('whereDate'),
            column,
            random.one(_operators),
            date.substring(0, 10),
          ],
        };
      case 9 || 10 || 11 || 12 when holds == Holds.text:
        final pattern = random.one(const [
          'a%', '%b', '%B%', 'abc', 'ABC', '%é%', '%É%', '_b_', r'100\%', //
          r'a\_b', '%', '', 'a_b', '%\'%',
        ]);
        return random.chance(40)
            ? [
                name('where'),
                column,
                random.one(const ['like', 'not like']),
                pattern,
              ]
            : [
                name(random.one(const ['whereLike', 'whereNotLike'])),
                column,
                pattern,
                if (random.chance(35)) true,
              ];
      case 13:
        return [name('where'), column, null];
      case 14:
        return [
          name('where'),
          column,
          random.one(const ['!=', '<>', '=']),
          null,
        ];
      case 15 when prefix.isEmpty && !or:
        return [
          'where',
          {
            for (final MapEntry(:key, value: kind)
                in random.some<MapEntry<String, Holds>>(
                  columns.entries.toList(),
                  2,
                ))
              if (kind != Holds.json) key: _valueFor(random, kind),
          },
        ];
      case 16 when holds == Holds.number:
        final same = [
          for (final MapEntry(:key, value: kind) in columns.entries)
            if (kind == holds) '$prefix$key',
        ];
        return [
          name(random.one(const ['whereAny', 'whereAll', 'whereNone'])),
          same,
          random.one(_operators),
          value,
        ];
      default:
        return random.chance(40)
            ? [name('where'), column, value]
            : [name('where'), column, random.one(_operators), value];
    }
  }

  Step _whereJson(Random random, String column, String Function(String) name) =>
      switch (random.nextInt(8)) {
        0 => [
          name('whereJsonContains'),
          '$column->tags',
          random.one(const ['a', 'b', 'A']),
        ],
        1 => [
          name('whereJsonContains'),
          '$column->tags',
          random.one(const [
            ['a', 'b'],
            <Object?>[],
            ['b'],
          ]),
        ],
        2 => [
          name('whereJsonLength'),
          '$column->tags',
          random.one(_operators),
          random.from(0, 2),
        ],
        3 => [
          name('where'),
          '$column->n',
          random.one(_operators),
          random.one(const [1, 5]),
        ],
        4 => [name('where'), '$column->ok', random.nextBool()],
        5 => [
          name(random.one(const ['whereNull', 'whereNotNull'])),
          random.one([column, '$column->lang', '$column->none']),
        ],
        6 => [
          name(random.one(const ['whereIn', 'whereNotIn'])),
          '$column->lang',
          const ['id', 'é'],
        ],
        _ => [
          name('where'),
          '$column->lang',
          random.one(const ['=', '!=']),
          random.one(const ['id', 'en', 'é']),
        ],
      };

  Step _ofRelations(Random random, String from, int depth) {
    final relations = ChanceTable.all[from]!.relations;
    final MapEntry(key: relation, value: to) = random
        .one<MapEntry<String, String>>(relations.entries.toList());
    Map<String, Object?> constraint({bool wide = true}) => {
      'steps': [
        for (var i = random.from(1, 2); i > 0; i--)
          wide && depth < 1 && random.chance(25)
              ? _existence(random, to, depth + 1)
              // A pivot table and the table of a parent have columns of the
              // same names.
              : _where(random, to, 1, prefix: '$to.'),
      ],
    };
    final numbers = [
      for (final MapEntry(:key, :value) in ChanceTable.all[to]!.columns.entries)
        if (value == Holds.number || value == Holds.fraction) key,
    ];
    switch (random.nextInt(9)) {
      case 0 || 1 || 2:
        return _existence(random, from, depth);
      case 3:
        return [
          'withCount',
          random.chance(50)
              ? [relation]
              : {
                  random.chance(50) ? relation : '$relation as some_count':
                      constraint(),
                },
        ];
      case 4:
        return [
          random.one(const ['withSum', 'withMax', 'withMin']),
          relation,
          random.one(numbers),
        ];
      case 5:
        return [
          'withExists',
          random.chance(50) ? relation : {relation: constraint()},
        ];
      case 6:
        final further = ChanceTable.all[to]!.relations.keys.toList();
        return [
          'with',
          random.chance(50) ? [relation] : ['$relation.${random.one(further)}'],
        ];
      default:
        final inner = constraint();
        (inner['steps']! as List).add([
          'orderBy',
          '$to.id',
          random.one(const ['asc', 'desc']),
        ]);
        if (from != to && const {'posts', 'tags'}.containsAll([from, to])) {
          // A tag may hang on a post twice: the order says which comes first.
          (inner['steps']! as List)
            ..add(['orderBy', 'post_tag.level'])
            ..add(['orderBy', 'post_tag.note']);
        }
        if (relation != 'user' && random.chance(40)) {
          (inner['steps']! as List).add(['limit', random.from(1, 3)]);
        }
        return [
          'with',
          {relation: inner},
        ];
    }
  }

  Step _existence(Random random, String from, int depth) {
    final MapEntry(key: relation, value: to) = random
        .one<MapEntry<String, String>>(
          ChanceTable.all[from]!.relations.entries.toList(),
        );
    final name = random.one(const [
      'has', 'doesntHave', 'orHas', 'whereHas', 'whereHas', //
      'whereDoesntHave', 'orWhereHas', 'orWhereDoesntHave',
    ]);
    if (!name.contains('here')) {
      final further = ChanceTable.all[to]!.relations.keys.toList();
      return [
        name,
        random.chance(70) ? relation : '$relation.${random.one(further)}',
      ];
    }
    return [
      name,
      relation,
      {
        'steps': [
          for (var i = random.from(1, 2); i > 0; i--)
            depth < 1 && random.chance(20)
                ? _existence(random, to, depth + 1)
                : _where(random, to, 1, prefix: '$to.'),
        ],
      },
    ];
  }

  Case _grouped(Random random) {
    final (from, by) = random.one(const [
      ('posts', 'user_id'), ('posts', 'title'), ('comments', 'body'), //
      ('comments', 'commentable_type'), ('users', 'age'), ('users', 'name'),
    ]);
    final number = switch (from) {
      'posts' => 'views',
      'comments' => 'likes',
      _ => 'age',
    };
    return _case(
      from,
      'table',
      [
        for (var i = random.from(0, 2); i > 0; i--) _where(random, from, 0),
        [
          'select',
          [
            by,
            {'raw': 'count(*) as n'},
            {'raw': 'max($number) as most'},
          ],
        ],
        [
          'groupBy',
          [by],
        ],
        if (random.chance(60))
          [
            'having',
            {'raw': 'count(*)'},
            random.one(_operators),
            random.from(1, 5),
          ],
        if (random.chance(20))
          [
            random.one(const ['having', 'orHaving']),
            {'raw': 'max($number)'},
            '>',
            random.from(1, 5),
          ],
        ['orderBy', by],
        if (random.chance(25)) ['limit', random.from(0, 6)],
      ],
      random.one([
        const ['get'],
        const ['count'],
        const ['exists'],
        const ['first'],
        ['paginate', random.from(1, 6), random.from(1, 3)],
        ['pluck', 'n', by],
      ]),
    );
  }

  Case _united(Random random) {
    List<Step> half(String from) => [
      [
        'select',
        ['id', if (from == 'posts') 'title as name' else 'name'],
      ],
      for (var i = random.from(0, 2); i > 0; i--) _where(random, from, 0),
      if (random.chance(20)) ...[
        ['orderBy', 'id'],
        ['limit', random.from(1, 9)],
      ],
    ];
    final other = random.one(const ['users', 'posts', 'tags']);
    return _case(
      'users',
      'table',
      [
        ...half('users'),
        [
          random.one(const ['union', 'unionAll']),
          {'table': other, 'steps': half(other)},
        ],
        // In binary order: what MySQL holds for one name are two here. Two
        // tables have the same ids.
        ['orderBy', 'id'],
        ['orderBy', 'name'],
        if (random.chance(30)) ['limit', random.from(0, 9)],
      ],
      random.one([
        const ['get'],
        const ['get'],
        const ['count'],
        const ['exists'],
        ['paginate', random.from(1, 9), random.from(1, 3)],
      ]),
    );
  }

  Case _joined(Random random) => _case(
    'posts',
    'table',
    [
      [
        random.one(const ['join', 'leftJoin']),
        'users',
        'posts.user_id',
        '=',
        'users.id',
      ],
      for (var i = random.from(0, 2); i > 0; i--)
        _where(random, 'posts', 0, prefix: 'posts.'),
      for (var i = random.from(0, 2); i > 0; i--)
        _where(random, 'users', 0, prefix: 'users.'),
      [
        'select',
        ['posts.id', 'posts.title', 'users.name as author', 'users.age'],
      ],
      ['orderBy', 'posts.id'],
      if (random.chance(30)) ['limit', random.from(0, 9)],
    ],
    random.one([
      const ['get'],
      const ['count'],
      const ['sum', 'users.age'],
      const ['pluck', 'title', 'id'],
      const ['pluck', 'author', 'id'],
      ['paginate', random.from(1, 9), random.from(1, 3)],
    ]),
  );

  /// What the guide says is another way on purpose is left out, and so is what
  /// has no one answer.
  @override
  bool isFair(Case one) {
    final steps = [
      for (final step in one['steps']! as List) step as List<Object?>,
    ];
    final names = {for (final step in steps) '${step.first}'};
    final end = one['end']! as List<Object?>;
    bool has(Set<String> any) => names.any(any.contains);
    // What counts rows off, or gives one of them, needs an order.
    final isCounted =
        const {
          'first', 'value', 'paginate', 'simplePaginate', 'cursorPaginate', //
          'chunk',
        }.contains(end.first) ||
        has(const {'limit', 'offset'});
    if (isCounted &&
        !steps.any(
          (step) =>
              '${step.first}'.startsWith('orderBy') &&
              (one['as'] == 'table' || '${step[1]}'.endsWith('id')),
        )) {
      return false;
    }
    // orm.md: the conditions of `onlyTrashed()` hold for the whole query.
    final conditions = {
      ...names,
      for (final step in steps)
        if (step.first == 'when')
          for (final branch in step.skip(2))
            for (final inner in (branch! as Map)['steps'] as List)
              '${(inner as List).first}',
    };
    if (names.contains('onlyTrashed') && conditions.any(_or.hasMatch)) {
      return false;
    }
    // database.md: the count of a grouped query is the one of some group.
    if (names.contains('groupBy') &&
        end.first == 'count' &&
        !names.contains('having')) {
      return false;
    }
    // database.md: `distinct().count()` counts the distinct rows.
    if (names.contains('distinct') && end.first != 'get') {
      return false;
    }
    // database.md: a limit is one of the rows, not of the one number.
    if (const {'count', 'sum', 'avg', 'min', 'max'}.contains(end.first) &&
        !has(const {'groupBy', 'union', 'unionAll'}) &&
        has(const {'limit', 'offset'})) {
      return false;
    }
    // Laravel counts a union without the order of its first query, whose limit
    // then takes other rows than the ones of `get()`.
    if (const {
          'count', 'sum', 'avg', 'min', 'max', 'paginate', //
        }.contains(end.first) &&
        !names.contains('groupBy') &&
        has(const {'union', 'unionAll'}) &&
        has(const {'limit', 'offset'})) {
      return false;
    }
    final select = steps
        .where((step) => step.first == 'select')
        .map((step) => step[1]! as List<Object?>)
        .firstOrNull;
    // database.md: a cursor reads each ordered column of the rows.
    if (select != null &&
        end.first == 'cursorPaginate' &&
        steps.any(
          (step) =>
              '${step.first}'.startsWith('orderBy') &&
              !select.contains(step[1]),
        )) {
      return false;
    }
    // Laravel gives the first column of the row for the one that is asked for.
    if (select != null &&
        one['as'] == 'table' &&
        end.first == 'value' &&
        select.first != end[1]) {
      return false;
    }
    if (select != null && one['as'] == 'model') {
      // orm.md: the keys of a relation are selected with it, and what
      // `withCount` adds stays when a `select` comes behind it.
      if (has(const {
        'with', 'withCount', 'withSum', 'withMin', 'withMax', 'withExists', //
      })) {
        return false;
      }
      if (const {'pluck', 'value'}.contains(end.first) &&
          !end
              .skip(1)
              .every(
                (column) =>
                    select.any((named) => '$named'.split('.').last == column),
              )) {
        return false;
      }
    }
    // orm.md: a constraint of an eager load holds when its relation is named
    // again, for one behind it.
    final loaded = [
      for (final step in steps)
        if (step case ['with', final Object of])
          '${of is Map ? of.keys.first : (of as List).first}'.split('.').first,
    ];
    return loaded.toSet().length == loaded.length && steps.every(_isFairStep);
  }

  static final RegExp _or = RegExp('^or[A-CE-Z]');

  static bool _isFairStep(List<Object?> step) {
    final name = '${step.first}';
    // database.md: what a column that is null contains is unknown, and so is
    // its opposite. In Laravel that is so on the servers, and not on SQLite.
    if (name.toLowerCase().endsWith('wherenot') &&
        _isSqlite &&
        jsonEncode(step).contains('JsonContains')) {
      return false;
    }
    // Laravel looks for a list in a JSON column on MySQL and PostgreSQL only.
    if (name.endsWith('JsonContains') && step[2] is List && _isSqlite) {
      return false;
    }
    final isOfRelation =
        name.startsWith('with') || RegExp('[hH]a(s|ve)').hasMatch(name);
    bool inside(Object? of) => switch (of) {
      {'steps': final List<Object?> inner} =>
        // orm.md: a constraint that starts with `orWhere` is joined with AND,
        // and the one of an eager load is a group.
        !(isOfRelation &&
                inner
                    .take(name == 'with' ? inner.length : 1)
                    .any((step) => _or.hasMatch('${(step! as List).first}'))) &&
            inner.every((step) => _isFairStep(step! as List<Object?>)),
      final Map<Object?, Object?> map => map.values.every(inside),
      _ => true,
    };
    return step.skip(1).every(inside);
  }

  static final bool _isSqlite =
      Platform.environment['DB_CONNECTION'] == 'sqlite';

  // ---------------------------------------------------------------- Daravel

  static List<Step> _stepsOf(Object? of) => [
    for (final step in (of! as Map)['steps'] as List<Object?>)
      step! as List<Object?>,
  ];

  static ModelQuery<Model> modelQuery(String table) => switch (table) {
    'users' => ChanceUser.definition.query(),
    'posts' => ChancePost.definition.query(),
    'comments' => ChanceComment.definition.query(),
    _ => ChanceTag.definition.query(),
  };

  static Object _column(Object? of) => switch (of) {
    {'raw': final String sql} => RawExpression(sql),
    _ => of! as String,
  };

  /// A step that Laravel's query builder has, on ours.
  static void _onTable(QueryBuilder query, Step step) {
    final [name as String, ...arguments] = step;
    Object? at(int i) => i < arguments.length ? arguments[i] : null;
    String text(int i) => at(i)! as String;
    final hasThree = arguments.length > 2;
    void nested(QueryBuilder inner) =>
        _stepsOf(at(0)).forEach((step) => _onTable(inner, step));
    switch (name) {
      case 'where' when at(0) is Map && (at(0)! as Map).containsKey('steps'):
        query.where(nested);
      case 'orWhere' when at(0) is Map:
        query.orWhere(nested);
      case 'whereNot':
        query.whereNot(nested);
      case 'orWhereNot':
        query.orWhereNot(nested);
      case 'where' when at(0) is Map:
        query.where(at(0)!);
      case 'where':
        hasThree
            ? query.where(text(0), at(1), at(2))
            : query.where(text(0), at(1));
      case 'orWhere':
        hasThree
            ? query.orWhere(text(0), at(1), at(2))
            : query.orWhere(text(0), at(1));
      case 'whereIn':
        query.whereIn(text(0), at(1)!);
      case 'whereNotIn':
        query.whereNotIn(text(0), at(1)!);
      case 'orWhereIn':
        query.orWhereIn(text(0), at(1)!);
      case 'orWhereNotIn':
        query.orWhereNotIn(text(0), at(1)!);
      case 'whereNull':
        query.whereNull(text(0));
      case 'whereNotNull':
        query.whereNotNull(text(0));
      case 'orWhereNull':
        query.orWhereNull(text(0));
      case 'orWhereNotNull':
        query.orWhereNotNull(text(0));
      case 'whereBetween' ||
          'whereNotBetween' ||
          'orWhereBetween' ||
          'orWhereNotBetween':
        final [low, high] = at(1)! as List<Object?>;
        (switch (name) {
          'whereBetween' => query.whereBetween,
          'whereNotBetween' => query.whereNotBetween,
          'orWhereBetween' => query.orWhereBetween,
          _ => query.orWhereNotBetween,
        })(text(0), low, high);
      case 'whereColumn':
        query.whereColumn(text(0), text(1), text(2));
      case 'orWhereColumn':
        query.orWhereColumn(text(0), text(1), text(2));
      case 'whereLike':
        query.whereLike(text(0), text(1), caseSensitive: at(2) == true);
      case 'whereNotLike':
        query.whereNotLike(text(0), text(1), caseSensitive: at(2) == true);
      case 'orWhereLike':
        query.orWhereLike(text(0), text(1), caseSensitive: at(2) == true);
      case 'orWhereNotLike':
        query.orWhereNotLike(text(0), text(1), caseSensitive: at(2) == true);
      case 'whereDate':
        query.whereDate(text(0), text(1), at(2));
      case 'orWhereDate':
        query.orWhereDate(text(0), text(1), at(2));
      case 'whereYear':
        query.whereYear(text(0), at(1)!, at(2));
      case 'orWhereYear':
        query.orWhereYear(text(0), at(1)!, at(2));
      case 'whereMonth':
        query.whereMonth(text(0), at(1)!);
      case 'orWhereMonth':
        query.orWhereMonth(text(0), at(1)!);
      case 'whereDay':
        query.whereDay(text(0), at(1)!);
      case 'orWhereDay':
        query.orWhereDay(text(0), at(1)!);
      case 'whereJsonContains':
        query.whereJsonContains(text(0), at(1));
      case 'orWhereJsonContains':
        query.orWhereJsonContains(text(0), at(1));
      case 'whereJsonLength':
        query.whereJsonLength(text(0), at(1)!, at(2));
      case 'orWhereJsonLength':
        query.orWhereJsonLength(text(0), at(1)!, at(2));
      case 'whereAny' ||
          'orWhereAny' ||
          'whereAll' ||
          'orWhereAll' ||
          'whereNone' ||
          'orWhereNone':
        (switch (name) {
          'whereAny' => query.whereAny,
          'orWhereAny' => query.orWhereAny,
          'whereAll' => query.whereAll,
          'orWhereAll' => query.orWhereAll,
          'whereNone' => query.whereNone,
          _ => query.orWhereNone,
        })((at(0)! as List).cast<String>(), text(1), at(2));
      case 'select':
        query.select([for (final column in at(0)! as List) _column(column)]);
      case 'distinct':
        query.distinct();
      case 'groupBy':
        query.groupBy((at(0)! as List).cast<Object>());
      case 'having':
        query.having(_column(at(0)), text(1), at(2));
      case 'orHaving':
        query.orHaving(_column(at(0)), text(1), at(2));
      case 'orderBy':
        query.orderBy(text(0), at(1) as String? ?? 'asc');
      case 'orderByDesc':
        query.orderByDesc(text(0));
      case 'latest':
        query.latest();
      case 'oldest':
        query.oldest();
      case 'limit':
        query.limit(at(0)! as int);
      case 'offset':
        query.offset(at(0)! as int);
      case 'join':
        query.join(text(0), text(1), text(2), text(3));
      case 'leftJoin':
        query.leftJoin(text(0), text(1), text(2), text(3));
      case 'union' || 'unionAll':
        final of = at(0)! as Map;
        final other = DB.table(of['table'] as String);
        _stepsOf(of).forEach((step) => _onTable(other, step));
        query.union(other, all: name == 'unionAll');
      default:
        throw StateError('No step: $name');
    }
  }

  static RelationConstraint _constraint(Object? of) =>
      (query) => _stepsOf(of).forEach((step) => onModel(query, step));

  static Object _relations(Object? of) => switch (of) {
    final Map<String, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) key: _constraint(value),
    },
    final List<Object?> list => list.cast<String>(),
    _ => of! as String,
  };

  /// A step on a query of models, where a closure of `where` has the query
  /// builder.
  static void onModel(ModelQuery<Model> query, Step step) {
    final [name as String, ...arguments] = step;
    Object? at(int i) => i < arguments.length ? arguments[i] : null;
    switch (name) {
      case 'when':
        query.when(at(0)! as bool, _constraint(at(1)), _constraint(at(2)));
      case 'withTrashed':
        query.withTrashed();
      case 'onlyTrashed':
        query.onlyTrashed();
      case 'has':
        query.has(at(0)!);
      case 'orHas':
        query.orHas(at(0)!);
      case 'doesntHave':
        query.doesntHave(at(0)!);
      case 'whereHas':
        query.whereHas(at(0)!, _constraint(at(1)));
      case 'orWhereHas':
        query.orWhereHas(at(0)!, _constraint(at(1)));
      case 'whereDoesntHave':
        query.whereDoesntHave(at(0)!, _constraint(at(1)));
      case 'orWhereDoesntHave':
        query.orWhereDoesntHave(at(0)!, _constraint(at(1)));
      case 'with':
        query.with_(_relations(at(0)));
      case 'withCount':
        query.withCount(_relations(at(0)));
      case 'withExists':
        query.withExists(_relations(at(0)));
      case 'withSum':
        query.withSum(_relations(at(0)), at(1)!);
      case 'withMax':
        query.withMax(_relations(at(0)), at(1)!);
      case 'withMin':
        query.withMin(_relations(at(0)), at(1)!);
      case 'latest':
        query.latest();
      case 'oldest':
        query.oldest();
      default:
        _onTable(query.builder, step);
    }
  }

  @override
  Future<Object?> answer(Case one) async {
    final steps = _stepsOf(one);
    final end = one['end']! as List<Object?>;
    final from = one['from']! as String;
    if (one['as'] == 'table') {
      final query = DB.table(from);
      for (final step in steps) {
        _onTable(query, step);
      }
      return _written(await _ofTable(query, end));
    }
    final query = modelQuery(from);
    for (final step in steps) {
      onModel(query, step);
    }
    return _written(await _ofModel(query, end));
  }

  /// As `Response.json` writes it.
  static Future<Object?> _written(Object? value) async {
    if (value == null) {
      return null;
    }
    final response = value is Responsable
        ? value.toResponse(Request.fake())
        : Response.json(value);
    return asPhp(jsonDecode(await response.bodyText()));
  }

  static Future<Object?> _ofTable(QueryBuilder query, Step end) async {
    final [name as String, ...arguments] = end;
    Object? at(int i) => i < arguments.length ? arguments[i] : null;
    return switch (name) {
      'get' => await query.get(),
      'first' => await query.first(),
      'count' => await query.count(),
      'exists' => await query.exists(),
      'doesntExist' => await query.doesntExist(),
      'avg' => await query.avg(at(0)!),
      'min' => await query.min(at(0)!),
      'max' => await query.max(at(0)!),
      'value' => await query.value<Object>(at(0)!),
      'simplePaginate' => await query.simplePaginate(
        perPage: at(0)! as int,
        page: at(1)! as int,
        path: '/list',
      ),
      'cursorPaginate' => await _toTheEnd(
        (cursor) => query.cursorPaginate(
          perPage: at(0)! as int,
          cursor: cursor,
          path: '/list',
        ),
      ),
      'sum' => await query.sum(at(0)!),
      'pluck' => await query.pluck(at(0)!, at(1)),
      'paginate' => await query.paginate(
        perPage: at(0)! as int,
        page: at(1)! as int,
        path: '/list',
      ),
      _ => throw StateError('No end: $name'),
    };
  }

  static Future<Object?> _ofModel(ModelQuery<Model> query, Step end) async {
    final [name as String, ...arguments] = end;
    Object? at(int i) => i < arguments.length ? arguments[i] : null;
    switch (name) {
      case 'get':
        return query.get();
      case 'first':
        return query.first();
      case 'count':
        return query.count();
      case 'exists':
        return query.exists();
      case 'doesntExist':
        return query.doesntExist();
      case 'sum':
        return query.sum(at(0)!);
      case 'avg':
        return query.avg(at(0)!);
      case 'min':
        return query.min(at(0)!);
      case 'max':
        return query.max(at(0)!);
      case 'pluck':
        return query.pluck(at(0)!, at(1));
      case 'value':
        return query.prepared().value<Object>(at(0)!);
      case 'paginate':
        return query.paginate(
          perPage: at(0)! as int,
          page: at(1)! as int,
          path: '/list',
        );
      case 'simplePaginate':
        return query.simplePaginate(
          perPage: at(0)! as int,
          page: at(1)! as int,
          path: '/list',
        );
      case 'cursorPaginate':
        return _toTheEnd(
          (cursor) => query.cursorPaginate(
            perPage: at(0)! as int,
            cursor: cursor,
            path: '/list',
          ),
        );
      case 'chunk':
        final pages = <Object?>[];
        await query.chunk(at(0)! as int, (models, page) {
          pages.add([for (final model in models) model.toJson()['id']]);
          return null;
        });
        return pages;
      default:
        throw StateError('No end: $name');
    }
  }

  /// The pages to the last one, and one back.
  static Future<Object?> _toTheEnd(
    Future<CursorPaginator<Object?>> Function(Cursor? cursor) page,
  ) async {
    final pages = <Object?>[];
    Cursor? cursor;
    for (var i = 0; i < 12; i++) {
      final one = await page(cursor);
      pages.add(await _written(one));
      cursor = Cursor.decode(one.nextCursor?.encode());
      if (cursor == null) {
        final back = Cursor.decode(one.previousCursor?.encode());
        if (back != null) {
          pages.add(await _written(await page(back)));
        }
        break;
      }
    }
    return pages;
  }

  // ------------------------------------------------------------- comparing

  @override
  String? difference(Case one, Object? laravel, Object? daravel) {
    final threw = laravel is Map && laravel.containsKey('throws');
    if (threw != (daravel is Map && daravel.containsKey('throws'))) {
      return threw ? 'Laravel throws' : 'Daravel throws';
    }
    if (threw) {
      return null;
    }
    final end = '${(one['end']! as List).first}';
    final isOrdered = (one['steps']! as List).any(
      (step) =>
          (step as List).first == 'orderBy' && '${step[1]}'.endsWith('id'),
    );
    final inOrder = {
      for (final step in one['steps']! as List)
        if (step case ['with', final Map<String, Object?> constrained])
          for (final MapEntry(key: relation, :value) in constrained.entries)
            if (jsonEncode(value).contains('"orderBy"')) relation,
    };
    final theirs = _comparable(laravel, end, isOrdered, inOrder);
    final ours = _comparable(daravel, end, isOrdered, inOrder);
    return sameJson(theirs, ours) ? null : 'the answer of $end';
  }

  static Object? _comparable(
    Object? said,
    String end,
    bool isOrdered,
    Set<String> inOrder,
  ) {
    final value = said is Map && said.length == 1 && said.containsKey('is')
        ? said['is']
        : said;
    if (const {'sum', 'avg', 'min', 'max'}.contains(end)) {
      final number = num.tryParse('$value');
      return number?.toDouble().toStringAsPrecision(10) ?? value;
    }
    final held = _related(value, inOrder);
    return !isOrdered && held is List
        ? ([for (final item in held) jsonEncode(item)]..sort())
        : held;
  }

  static final RegExp _aggregate = RegExp('_(sum|avg|min|max)_');

  /// [value] with the rows of each relation by their id: a relation that is
  /// not loaded [inOrder] has none, and one with a pivot may have a row twice,
  /// with a pivot of its own each. PHP's driver of PostgreSQL gives a fraction
  /// as a text before PHP 8.4, so what `withSum` and the like add is read as a
  /// number.
  static Object? _related(Object? value, Set<String> inOrder) =>
      switch (value) {
        final List<Object?> list => [
          for (final item in list) _related(item, inOrder),
        ],
        final Map<Object?, Object?> map => {
          // One order of the keys, for what is compared as text.
          for (final MapEntry(:key, :value)
              in map.entries.toList()
                ..sort((a, b) => '${a.key}'.compareTo('${b.key}')))
            key:
                const {'posts', 'tags', 'comments'}.contains(key) &&
                    value is List &&
                    value.every(
                      (row) =>
                          row is Map &&
                          row['id'] is int &&
                          (!inOrder.contains(key) || row.containsKey('pivot')),
                    )
                ? ([for (final row in value) _related(row, inOrder)! as Map]
                    ..sort(
                      (a, b) => switch ((a['id'] as int) - (b['id'] as int)) {
                        0 => jsonEncode(a).compareTo(jsonEncode(b)),
                        final order => order,
                      },
                    ))
                : _aggregate.hasMatch('$key')
                ? num.tryParse('$value')?.toDouble() ?? value
                : _related(value, inOrder),
        },
        _ => value,
      };

  // ---------------------------------------------------------------- smaller

  @override
  Iterable<Case> smaller(Case one) sync* {
    final steps = one['steps']! as List<Object?>;
    for (final less in _fewer(steps)) {
      yield {...one, 'steps': less};
    }
    final end = one['end']! as List<Object?>;
    if (end.first != 'get' && end.first != 'cursorPaginate') {
      yield {
        ...one,
        'end': ['get'],
      };
    }
  }

  static Iterable<List<Object?>> _fewer(List<Object?> steps) sync* {
    for (var i = 0; i < steps.length; i++) {
      // An order is not taken away while rows are counted off.
      final name = '${(steps[i]! as List).first}';
      final isLast = i == steps.length - 1;
      if (name == 'orderBy' && '${(steps[i]! as List)[1]}'.endsWith('id')) {
        if (!isLast || steps.length == 1) {
          continue;
        }
      }
      if (name == 'select' || name == 'groupBy') {
        continue;
      }
      yield [...steps]..removeAt(i);
    }
    for (final (i, step) in steps.indexed) {
      for (final less in _less(step! as List<Object?>)) {
        yield [...steps]..[i] = less;
      }
    }
  }

  static Iterable<List<Object?>> _less(List<Object?> step) sync* {
    for (var i = 1; i < step.length; i++) {
      final argument = step[i];
      if (argument is Map && argument['steps'] is List) {
        final inner = argument['steps'] as List<Object?>;
        for (final less in _fewer(inner)) {
          if (less.isNotEmpty) {
            yield [...step]..[i] = {...argument, 'steps': less};
          }
        }
        if (step.first == 'where' && inner.length == 1) {
          yield inner.single! as List<Object?>;
        }
      } else if (argument is Map && argument.values.firstOrNull is Map) {
        for (final MapEntry(:key, :value) in argument.entries) {
          final inner = (value as Map)['steps'] as List<Object?>;
          for (final less in _fewer(inner)) {
            yield [...step]
              ..[i] = {
                ...argument,
                key: {'steps': less},
              };
          }
        }
      } else if (argument is List &&
          argument.length > 1 &&
          '${step.first}'.endsWith('In')) {
        for (var j = 0; j < argument.length; j++) {
          yield [...step]..[i] = ([...argument]..removeAt(j));
        }
      }
    }
  }

  @override
  String family(Case one) {
    String names(Object? steps) =>
        [for (final step in steps! as List) _name(step as List<Object?>)]
            .join(' ');
    return '${one['as']} ${names(one['steps'])} ${(one['end']! as List).first}';
  }

  static String _name(List<Object?> step) {
    final inner = <String>{};
    void visit(Object? of) {
      if (of is Map) {
        if (of['steps'] case final List<Object?> steps) {
          inner.addAll(steps.map((step) => _name(step! as List<Object?>)));
        } else {
          of.values.forEach(visit);
        }
      }
    }

    step.skip(1).forEach(visit);
    return inner.isEmpty
        ? '${step.first}'
        : '${step.first}(${inner.join(' ')})';
  }
}
