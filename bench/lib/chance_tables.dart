import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'chance.dart';

/// The tables of the queries and the writes by chance, forty rows each,
/// and their models, which `by_chance.php` has too.
final class ChanceUser extends Model {
  static final ModelDefinition<ChanceUser> definition =
      ModelDefinition<ChanceUser>(
        table: 'users',
        factory: ChanceUser.new,
        morphClass: 'user',
        softDeletes: true,
        guarded: const [],
        casts: {
          'active': Cast.boolean,
          'score': Cast.decimalString(2),
          'meta': Cast.json,
          'born': Cast.date,
        },
        relations: {
          'posts': () => HasMany<ChancePost>(
            () => ChancePost.definition,
            foreignKey: 'user_id',
          ),
          'comments': () => MorphMany<ChanceComment>(
            () => ChanceComment.definition,
            morphName: 'commentable',
          ),
        },
      );

  @override
  ModelDefinition<ChanceUser> get modelDefinition => definition;
}

final class ChancePost extends Model {
  static final ModelDefinition<ChancePost> definition =
      ModelDefinition<ChancePost>(
        table: 'posts',
        factory: ChancePost.new,
        morphClass: 'post',
        softDeletes: true,
        guarded: const [],
        casts: {
          'rating': Cast.decimal,
          'published_at': Cast.dateTime,
          'meta': Cast.json,
        },
        relations: {
          'user': () => BelongsTo<ChanceUser>(
            () => ChanceUser.definition,
            foreignKey: 'user_id',
          ),
          'tags': () => BelongsToMany<ChanceTag>(
            () => ChanceTag.definition,
            pivotTable: 'post_tag',
            foreignPivotKey: 'post_id',
            relatedPivotKey: 'tag_id',
            withPivot: const ['level', 'note'],
          ),
          'comments': () => MorphMany<ChanceComment>(
            () => ChanceComment.definition,
            morphName: 'commentable',
          ),
        },
      );

  @override
  ModelDefinition<ChancePost> get modelDefinition => definition;
}

final class ChanceComment extends Model {
  static final ModelDefinition<ChanceComment> definition =
      ModelDefinition<ChanceComment>(
        table: 'comments',
        factory: ChanceComment.new,
        guarded: const [],
        relations: {
          'user': () => BelongsTo<ChanceUser>(
            () => ChanceUser.definition,
            foreignKey: 'user_id',
          ),
        },
      );

  @override
  ModelDefinition<ChanceComment> get modelDefinition => definition;
}

final class ChanceTag extends Model {
  static final ModelDefinition<ChanceTag> definition =
      ModelDefinition<ChanceTag>(
        table: 'tags',
        factory: ChanceTag.new,
        timestamps: false,
        guarded: const [],
        relations: {
          'posts': () => BelongsToMany<ChancePost>(
            () => ChancePost.definition,
            pivotTable: 'post_tag',
            foreignPivotKey: 'tag_id',
            relatedPivotKey: 'post_id',
            withPivot: const ['level'],
            withTimestamps: true,
          ),
        },
      );

  @override
  ModelDefinition<ChanceTag> get modelDefinition => definition;
}

enum ChanceLevel { low, high }

/// A cast of every kind.
final class ChanceVault extends Model {
  static final ModelDefinition<ChanceVault> definition =
      ModelDefinition<ChanceVault>(
        table: 'vaults',
        factory: ChanceVault.new,
        guarded: const [],
        casts: {
          'flag': Cast.boolean,
          'hits': Cast.integer,
          'price': Cast.decimalString(2),
          'day': Cast.date,
          'at': Cast.dateTimeFormat('Y-m-d H:i'),
          'options': Cast.json,
          'secret': Cast.encryptedJson,
          'level': Cast.enumeration(ChanceLevel.values),
        },
      );

  @override
  ModelDefinition<ChanceVault> get modelDefinition => definition;
}

/// What a column holds, which says what it is compared with.
enum Holds { id, number, fraction, text, truth, json, day, time }

/// A table as the generators know it.
final class ChanceTable {
  const ChanceTable(this.columns, [this.relations = const {}]);

  final Map<String, Holds> columns;

  /// The tables of its relations by their names.
  final Map<String, String> relations;

  static const Map<String, ChanceTable> all = {
    'users': ChanceTable(
      {
        'id': Holds.id,
        'name': Holds.text,
        'email': Holds.text,
        'age': Holds.number,
        'score': Holds.fraction,
        'active': Holds.truth,
        'meta': Holds.json,
        'born': Holds.day,
        'created_at': Holds.time,
      },
      {'posts': 'posts', 'comments': 'comments'},
    ),
    'posts': ChanceTable(
      {
        'id': Holds.id,
        'user_id': Holds.number,
        'title': Holds.text,
        'views': Holds.number,
        'rating': Holds.fraction,
        'published_at': Holds.time,
        'meta': Holds.json,
        'created_at': Holds.time,
      },
      {'user': 'users', 'tags': 'tags', 'comments': 'comments'},
    ),
    'comments': ChanceTable(
      {
        'id': Holds.id,
        'user_id': Holds.number,
        'body': Holds.text,
        'likes': Holds.number,
        'created_at': Holds.time,
      },
      {'user': 'users'},
    ),
    'tags': ChanceTable(
      {'id': Holds.id, 'name': Holds.text, 'weight': Holds.number},
      {'posts': 'posts'},
    ),
  };

  static const List<Object?> words = [
    'abc', 'ABC', 'Abc', 'a b', 'é', 'É', 'bc', '100%', 'a_b', '', //
    '5', r'a\b', "it's", '日本', null,
  ];
  static const List<String> times = [
    '2026-01-15 00:00:00', '2026-01-15 10:30:00', '2026-01-16 23:59:59', //
    '2025-12-31 10:30:00', '2024-02-29 08:00:00', '2026-07-01 12:00:00',
  ];
  static const List<Object?> _metas = [
    null,
    {
      'lang': 'id',
      'tags': ['a', 'b'],
      'n': 1,
    },
    {'lang': null, 'tags': <Object?>[], 'n': 5},
    {
      'lang': 'en',
      'tags': ['b'],
      'ok': true,
    },
    {
      'tags': ['A', 1],
      'ok': false,
      'n': '5',
    },
    {
      'lang': 'é',
      'in': {'a': 1},
    },
  ];

  /// The statements that make the tables anew for [driver] (Laravel's name).
  static List<String> statements(String driver) {
    final random = Random(38);
    final pgsql = driver == 'pgsql', sqlite = driver == 'sqlite';
    final id = sqlite
        ? 'id integer primary key'
        : pgsql
        ? 'id bigserial primary key'
        : 'id bigint unsigned auto_increment primary key';
    final truth = pgsql ? 'boolean' : 'tinyint(1)';
    final json = sqlite ? 'text' : 'json';
    final time = sqlite
        ? 'datetime'
        : pgsql
        ? 'timestamp(0)'
        : 'timestamp';
    final fraction = pgsql ? 'double precision' : 'double';
    String literal(Object? value) => switch (value) {
      null => 'null',
      final bool it => pgsql ? '$it' : (it ? '1' : '0'),
      final num it => '$it',
      final Map<Object?, Object?> it => literal(jsonEncode(it)),
      _ => "'${_escaped('$value', driver)}'",
    };
    T? maybe<T>(T value) => random.chance(20) ? null : value;
    List<String> table(
      String name,
      String columns,
      Map<String, Object?> Function(int id) row,
    ) {
      final rows = [for (var id = 1; id <= 40; id++) row(id)];
      return [
        'drop table if exists $name',
        'create table $name ($columns)',
        'insert into $name (${rows.first.keys.join(', ')}) values '
            '${[for (final row in rows) '(${row.values.map(literal).join(', ')})'].join(', ')}',
        if (pgsql && name != 'post_tag') "select setval('${name}_id_seq', 40)",
      ];
    }

    final stamps =
        'created_at $time null, updated_at $time null, deleted_at $time null';
    Map<String, Object?> stamp({bool trash = true}) => {
      'created_at': random.one(times),
      'updated_at': random.one(times),
      if (trash) 'deleted_at': random.chance(20) ? random.one(times) : null,
    };
    return [
      ...table(
        'users',
        '$id, name varchar(60), email varchar(60) unique, age int, '
            'score decimal(8,2), active $truth not null, meta $json, '
            'born date, $stamps',
        (id) => {
          'id': id,
          'name': random.one(words),
          'email': id % 5 == 0 ? null : 'u$id@example.com',
          'age': maybe(random.nextInt(8)),
          'score': maybe(random.nextInt(40) / 4),
          'active': random.nextBool(),
          'meta': random.one(_metas),
          'born': maybe(random.one(times).substring(0, 10)),
          ...stamp(),
        },
      ),
      ...table(
        'posts',
        '$id, user_id bigint, title varchar(60), views int, rating $fraction, '
            'published_at $time null, meta $json, $stamps',
        (id) => {
          'id': id,
          'user_id': maybe(random.from(1, 12)),
          'title': random.one(words) ?? 'none',
          'views': maybe(random.nextInt(8)),
          'rating': maybe(random.nextInt(8) + 0.5),
          'published_at': maybe(random.one(times)),
          'meta': random.one(_metas),
          ...stamp(),
        },
      ),
      ...table(
        'comments',
        '$id, commentable_type varchar(40), commentable_id bigint, '
            'user_id bigint, body varchar(60), likes int, '
            'created_at $time null, updated_at $time null',
        (id) => {
          'id': id,
          'commentable_type': random.one(const ['user', 'post']),
          'commentable_id': random.from(1, 12),
          'user_id': maybe(random.from(1, 12)),
          'body': random.one(words),
          'likes': maybe(random.nextInt(8)),
          ...stamp(trash: false),
        },
      ),
      ...table(
        'tags',
        '$id, name varchar(60), weight int',
        (id) => {
          'id': id,
          'name': random.one(words),
          'weight': maybe(random.nextInt(8)),
        },
      ),
      ...table(
        'vaults',
        '$id, code varchar(20) unique, flag $truth, hits int, '
            'price decimal(8,2), day date, at $time null, options $json, '
            'secret text, level varchar(10), created_at $time null, '
            'updated_at $time null',
        (id) => {
          'id': id,
          'code': 'v$id',
          'flag': maybe(random.nextBool()),
          'hits': maybe(random.nextInt(8)),
          'price': maybe(random.nextInt(40) / 4),
          'day': maybe(random.one(times).substring(0, 10)),
          'at': maybe(random.one(times)),
          'options': random.one(_metas),
          'level': random.one(const ['low', 'high', null]),
          ...stamp(trash: false),
        },
      ),
      ...table(
        'post_tag',
        'post_id bigint, tag_id bigint, level int, note varchar(60), '
            'created_at $time null, updated_at $time null',
        (id) => {
          'post_id': random.from(1, 12),
          'tag_id': random.from(1, 8),
          'level': maybe(random.nextInt(5)),
          'note': random.one(words),
        },
      ),
    ];
  }

  static String _escaped(String text, String driver) => text
      .replaceAll(r'\', driver == 'mysql' || driver == 'mariadb' ? r'\\' : r'\')
      .replaceAll("'", "''");
}
