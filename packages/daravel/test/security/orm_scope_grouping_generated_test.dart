@Tags(['security'])
library;

import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Generated queries (fixed seed) of `where` / `orWhere` / nested groups /
/// `whereNot` / local scopes / `whereHas`, on models with a global scope, a
/// named global scope, a global scope holding an `OR`, soft deletes only and
/// nothing. Every row each query reads or writes is checked against an
/// evaluation in Dart of the predicate the query means: the query's own
/// conditions (`AND` before `OR`, each local scope and `whereHas`
/// constraint grouped) with every global scope and the soft delete
/// constraint `AND`-ed to all of them, in SQL's three-valued logic.
void main() {
  late DatabaseManager db;
  final seed = Random(20261201);
  final authorRows = _authorRows(seed);
  final noteRows = _noteRows(seed);

  setUpAll(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    final schema = SchemaBuilder(await db.executor());
    await schema.create('gen_authors', (t) {
      t.id();
      t.string('name');
      t.integer('active');
    });
    await schema.create('gen_notes', (t) {
      t.id();
      t.integer('tenant_id');
      t.integer('author_id');
      t.string('title');
      t.string('kind').nullable();
      t.timestamp('deleted_at').nullable();
    });
    await db.table('gen_authors').insert(authorRows);
    await db.table('gen_notes').insert(noteRows);
  });
  tearDownAll(() => db.closeAll());

  Future<void> resetNotes() async {
    await db.table('gen_notes').delete();
    await db.table('gen_notes').insert(noteRows);
  }

  test('reads match the evaluated predicate', () async {
    final random = Random(1);
    var withOr = 0;
    var nonEmpty = 0;
    for (var i = 0; i < 600; i++) {
      final generated = _Generator(random, authorRows).query(db);
      final expected = [
        for (final row in noteRows)
          if (generated.intended(row, _Write.none) == true) row['id'],
      ];
      final models = await generated.query.get();
      final ids = [for (final m in models) m.attributes['id']]
        ..sort((a, b) => (a! as int).compareTo(b! as int));
      expect(
        ids,
        expected,
        reason: '${generated.description}\n${generated.query.toSql()}',
      );
      expect(await generated.query.count(), expected.length);
      // The query is unchanged by running it.
      expect(
        [for (final m in await generated.query.get()) m.attributes['id']]
          ..sort((a, b) => (a! as int).compareTo(b! as int)),
        expected,
      );
      if (generated.hasOr) {
        withOr++;
      }
      if (expected.isNotEmpty) {
        nonEmpty++;
      }
    }
    expect(withOr, greaterThan(300));
    expect(nonEmpty, greaterThan(200));
  });

  test('writes change exactly the rows of the evaluated predicate', () async {
    final random = Random(2);
    var refusals = 0;
    for (var i = 0; i < 300; i++) {
      await resetNotes();
      final generated = _Generator(random, authorRows).query(db);
      final write = _Write.values[1 + random.nextInt(_Write.values.length - 1)];
      // A write to trashed rows alone, of a model that has none: refused.
      final refused =
          !generated.softDeletes &&
          (write == _Write.restore || generated.trash.contains('onlyTrashed'));
      final expected = [
        for (final row in noteRows)
          if (!refused && generated.intended(row, write) == true) row['id'],
      ];
      final before = await _state(db);
      final query = generated.query;
      Future<void> run() async {
        switch (write) {
          case _Write.update:
            await query.update({'title': 'written'});
          case _Write.delete:
            await query.delete();
          case _Write.forceDelete:
            await query.forceDelete();
          case _Write.restore:
            await query.restore();
          case _Write.increment:
            await query.increment('author_id', 100);
          case _Write.none:
            break;
        }
      }

      if (refused) {
        refusals++;
        await expectLater(
          run(),
          throwsStateError,
          reason: '$write ${generated.description}',
        );
      } else {
        await run();
      }
      final after = await _state(db);
      final changed = [
        for (final MapEntry(:key, :value) in before.entries)
          if (after[key] != value) key,
      ];
      expect(changed, expected, reason: '$write ${generated.description}');
    }
    expect(refusals, greaterThan(5));
  });
}

Future<Map<int, String>> _state(DatabaseManager db) async => {
  for (final row in await db.table('gen_notes').orderBy('id').get())
    row['id']! as int: '$row',
};

List<Map<String, Object?>> _authorRows(Random random) => [
  for (var id = 1; id <= 4; id++)
    {'id': id, 'name': 'a$id', 'active': random.nextBool() ? 1 : 0},
];

const _titles = ['x', 'y', 'z'];
const _kinds = ['k', 'public', null];

List<Map<String, Object?>> _noteRows(Random random) => [
  for (var id = 1; id <= 40; id++)
    {
      'id': id,
      'tenant_id': 1 + random.nextInt(3),
      // Author 5 has no row.
      'author_id': 1 + random.nextInt(5),
      'title': _titles[random.nextInt(_titles.length)],
      'kind': _kinds[random.nextInt(_kinds.length)],
      'deleted_at': random.nextInt(10) < 3 ? '2026-01-01 00:00:00' : null,
    },
];

enum _Write { none, update, delete, forceDelete, restore, increment }

/// A condition on a row in SQL's three-valued logic: `null` is unknown.
typedef _Pred = bool? Function(Map<String, Object?> row);

bool? _and(bool? a, bool? b) =>
    a == false || b == false ? false : (a == null || b == null ? null : true);

bool? _or(bool? a, bool? b) =>
    a == true || b == true ? true : (a == null || b == null ? null : false);

bool? _not(bool? a) => a == null ? null : !a;

/// The conditions of one `WHERE` list: [_Term.or] joins a term with `OR`,
/// otherwise `AND`, and `AND` binds tighter.
final class _Term {
  _Term(this.or, this.pred);
  final bool or;
  final _Pred pred;
}

_Pred _evaluate(List<_Term> terms) => (row) {
  if (terms.isEmpty) {
    return true;
  }
  bool? result = false;
  var run = terms.first.pred(row);
  for (final term in terms.skip(1)) {
    if (term.or) {
      result = _or(result, run);
      run = term.pred(row);
    } else {
      run = _and(run, term.pred(row));
    }
  }
  return _or(result, run);
};

final class _Generated {
  _Generated(
    this.query,
    this.terms,
    this.scope,
    this.softDeletes,
    this.trash,
    this.description,
    this.hasOr,
  );

  final ModelQuery<Model> query;
  final List<_Term> terms;

  /// The global scopes that apply, `AND`-ed (null: none).
  final _Pred? scope;
  final bool softDeletes;

  /// The trash flag calls made, in order (`withTrashed`, `onlyTrashed`,
  /// `withoutTrashed`, `withoutGlobalScopes`).
  final List<String> trash;

  /// Whether `withoutGlobalScopes()` was called.
  bool get withoutScopes => trash.contains('withoutGlobalScopes');
  final String description;
  final bool hasOr;

  /// Laravel's effect of the calls: onlyTrashed and withoutTrashed add a
  /// condition that stays; withTrashed, onlyTrashed, withoutTrashed and
  /// withoutGlobalScopes drop the default `deleted_at IS NULL`. forceDelete
  /// drops it too; restore writes the soft deleted rows only.
  bool? intended(Map<String, Object?> row, _Write write) {
    var result = _evaluate(terms)(row);
    if (!withoutScopes && scope != null) {
      result = _and(result, scope!(row));
    }
    if (!softDeletes) {
      return result;
    }
    final deleted = row['deleted_at'] != null;
    final only = trash.contains('onlyTrashed') || write == _Write.restore;
    final without = trash.contains('withoutTrashed');
    final dropsDefault =
        only ||
        without ||
        withoutScopes ||
        trash.contains('withTrashed') ||
        write == _Write.forceDelete;
    if (only) {
      result = _and(result, deleted);
    }
    if (without || !dropsDefault) {
      result = _and(result, !deleted);
    }
    return result;
  }
}

final class _Generator {
  _Generator(this.random, this.authors);

  final Random random;
  final List<Map<String, Object?>> authors;
  final List<String> _description = [];
  var _hasOr = false;

  T _pick<T>(List<T> items) => items[random.nextInt(items.length)];

  _Generated query(DatabaseManager db) {
    final variant = random.nextInt(7);
    final (
      ModelDefinition<Model> definition,
      _Pred? scope,
      bool softDeletes,
    ) = switch (variant) {
      0 => (GenScoped.definition, (r) => r['tenant_id'] == 1, true),
      1 => (GenNamed.definition, (r) => r['tenant_id'] == 2, true),
      2 => (
        GenOrScope.definition,
        (r) => _or(r['tenant_id'] == 1, _eq(r['kind'], 'public')),
        true,
      ),
      3 => (GenSoft.definition, null, true),
      // A global scope ending in a local scope holding an OR.
      4 => (
        GenNestedScope.definition,
        (r) => _and(
          r['tenant_id'] == 1,
          _or(_eq(r['kind'], 'k'), _eq(r['author_id'], 2)),
        ),
        true,
      ),
      // A global scope starting with orWhere: joined with AND all the same.
      5 => (GenOrFirstScope.definition, (r) => r['tenant_id'] == 3, true),
      _ => (GenPlain.definition, null, false),
    };
    _description.add(
      [
        'scoped',
        'named',
        'orScope',
        'soft',
        'nestedScope',
        'orFirstScope',
        'plain',
      ][variant],
    );
    final query = definition.query(db: db);
    _Pred? scopePred = scope;
    // Up to three trash flag calls, in any order, repeats allowed.
    final trash = [
      for (var i = random.nextInt(4); i > 0; i--)
        _pick([
          'withTrashed',
          'onlyTrashed',
          'withoutTrashed',
          'withoutGlobalScopes',
        ]),
    ];
    final withoutNamed = variant == 1 && random.nextInt(3) == 0;
    // The flags are called before or after the conditions: neither order
    // changes the query.
    final flagsFirst = random.nextBool();
    void flags() {
      for (final call in trash) {
        switch (call) {
          case 'withTrashed':
            query.withTrashed();
          case 'onlyTrashed':
            query.onlyTrashed();
          case 'withoutTrashed':
            query.withoutTrashed();
          default:
            query.withoutGlobalScopes();
        }
      }
      if (withoutNamed) {
        query.withoutGlobalScope('tenant');
      }
    }

    if (withoutNamed) {
      scopePred = null;
    }
    _description.add(
      'trash=$trash withoutGlobalScope(tenant)=$withoutNamed '
      'flagsFirst=$flagsFirst',
    );
    if (flagsFirst) {
      flags();
    }
    final terms = <_Term>[];
    final count = 1 + random.nextInt(4);
    for (var i = 0; i < count; i++) {
      _topLevel(query, terms, i == 0);
    }
    if (!flagsFirst) {
      flags();
    }
    return _Generated(
      query,
      terms,
      scopePred,
      softDeletes,
      trash,
      _description.join(' '),
      _hasOr,
    );
  }

  /// One condition on [query] (a model query), mirrored in [terms].
  void _topLevel(ModelQuery<Model> query, List<_Term> terms, bool first) {
    switch (random.nextInt(8)) {
      case 0:
        // A local scope holding an OR: grouped after what came before.
        final kind = _pick(['k', 'public']);
        final author = 1 + random.nextInt(5);
        query.scope('pick', [kind, author]);
        _hasOr = true;
        final before = List<_Term>.of(terms);
        bool? scoped(Map<String, Object?> r) =>
            _or(_eq(r['kind'], kind), _eq(r['author_id'], author));
        final pred = before.isEmpty
            ? scoped
            : (Map<String, Object?> r) => _and(_evaluate(before)(r), scoped(r));
        terms
          ..clear()
          ..add(_Term(false, pred));
        _description.add('scope(pick, $kind, $author)');
      case 1:
        final or = !first && random.nextBool();
        final not = random.nextInt(3) == 0;
        var inner = <_Term>[];
        final constraint = <void Function(QueryBuilder)>[];
        final size = 1 + random.nextInt(3);
        // A constraint may start with orWhere: it is joined to the
        // correlation with AND all the same.
        final orFirst = random.nextInt(4) == 0;
        if (orFirst) {
          _description.add('constraint starts with OR');
        }
        for (var i = 0; i < size; i++) {
          constraint.add(
            _leaf(inner, i == 0, _authorColumns, forceOr: i == 0 && orFirst),
          );
        }
        // A constraint may end in a local scope holding an OR.
        final names = random.nextInt(3) == 0
            ? [
                _pick(['a1', 'a2']),
                _pick(['a3', 'a4']),
              ]
            : null;
        if (names != null) {
          final before = inner;
          inner = [
            _Term(
              false,
              (a) => _and(
                _evaluate(before)(a),
                _or(_eq(a['name'], names[0]), _eq(a['name'], names[1])),
              ),
            ),
          ];
          _description.add('then scope(either, $names)');
        }
        void apply(ModelQuery<Model> q) {
          for (final c in constraint) {
            c(q.builder);
          }
          if (names != null) {
            q.scope('either', names);
          }
        }

        final constraintTerms = inner;
        bool exists(Map<String, Object?> r) => authors.any(
          (a) =>
              a['id'] == r['author_id'] &&
              a['active'] == 1 &&
              _evaluate(constraintTerms)(a) == true,
        );
        if (not) {
          or
              ? query.orWhereDoesntHave('author', apply)
              : query.whereDoesntHave('author', apply);
        } else {
          or
              ? query.orWhereHas('author', apply)
              : query.whereHas('author', apply);
        }
        if (or) {
          _hasOr = true;
        }
        terms.add(_Term(or, (r) => not ? !exists(r) : exists(r)));
        _description.add('${or ? 'or' : ''}${not ? 'doesntHave' : 'has'}');
      default:
        final add = _leaf(terms, first, _noteColumns);
        add(query.builder);
    }
  }

  static const _noteColumns = {
    'tenant_id': [1, 2, 3],
    'author_id': [1, 2, 3, 4, 5],
    'title': _titles,
    'kind': ['k', 'public'],
  };

  static const _authorColumns = {
    'name': ['a1', 'a2', 'a3', 'a4'],
    'id': [1, 2, 3, 4],
  };

  /// A random condition: added to [terms] now, to a builder by the function
  /// returned.
  void Function(QueryBuilder) _leaf(
    List<_Term> terms,
    bool first,
    Map<String, List<Object>> columns, {
    int depth = 0,
    bool forceOr = false,
  }) {
    final or = forceOr || (!first && random.nextBool());
    if (or) {
      _hasOr = true;
    }
    final boolean = or ? 'OR' : 'AND';
    final column = _pick(columns.keys.toList());
    final values = columns[column]!;
    final kind = random.nextInt(depth < 2 ? 7 : 5);
    switch (kind) {
      case 0:
        final v = _pick(values);
        terms.add(_Term(or, (r) => _eq(r[column], v)));
        _description.add('$boolean $column = $v');
        return (b) => b.where(column, '=', v, boolean);
      case 1:
        final v = _pick(values);
        terms.add(_Term(or, (r) => _not(_eq(r[column], v))));
        _description.add('$boolean $column <> $v');
        return (b) => b.where(column, '<>', v, boolean);
      case 2:
        final list = [_pick(values), _pick(values)];
        terms.add(
          _Term(or, (r) => r[column] == null ? null : list.contains(r[column])),
        );
        _description.add('$boolean $column IN $list');
        return (b) => b.whereIn(column, list, boolean: boolean);
      case 3:
        final nullable = columns.containsKey('kind') ? 'kind' : 'name';
        terms.add(_Term(or, (r) => r[nullable] == null));
        _description.add('$boolean $nullable IS NULL');
        return (b) => b.whereNull(nullable, boolean: boolean);
      case 4:
        final nullable = columns.containsKey('kind') ? 'kind' : 'name';
        terms.add(_Term(or, (r) => r[nullable] != null));
        _description.add('$boolean $nullable IS NOT NULL');
        return (b) => b.whereNull(nullable, not: true, boolean: boolean);
      default:
        // A nested group, negated for kind 6.
        final not = kind == 6;
        final inner = <_Term>[];
        final children = <void Function(QueryBuilder)>[];
        _description.add('$boolean ${not ? 'NOT ' : ''}(');
        final size = 1 + random.nextInt(3);
        for (var i = 0; i < size; i++) {
          children.add(_leaf(inner, i == 0, columns, depth: depth + 1));
        }
        _description.add(')');
        terms.add(
          _Term(or, (r) {
            final value = _evaluate(inner)(r);
            return not ? _not(value) : value;
          }),
        );
        void group(QueryBuilder g) {
          for (final child in children) {
            child(g);
          }
        }

        return not
            ? (b) => b.whereNot(group, boolean)
            : (b) => b.where(group, null, null, boolean);
    }
  }
}

bool? _eq(Object? value, Object expected) =>
    value == null ? null : value == expected;

ScopeFn<T> _pickScope<T extends Model>() =>
    (q, args) => q.where('kind', args[0]).orWhere('author_id', args[1]);

Map<String, RelationFactory> _relations() => {
  'author': () =>
      BelongsTo<GenAuthor>(() => GenAuthor.definition, foreignKey: 'author_id'),
};

final class GenAuthor extends Model {
  static final ModelDefinition<GenAuthor> definition =
      ModelDefinition<GenAuthor>(
        table: 'gen_authors',
        factory: GenAuthor.new,
        guarded: [],
        timestamps: false,
        globalScopes: [(q) => q.where('active', 1)],
        scopes: {
          'either': (q, args) =>
              q.where('name', args[0]).orWhere('name', args[1]),
        },
      );
  @override
  ModelDefinition<GenAuthor> get modelDefinition => GenAuthor.definition;
}

final class GenNestedScope extends Model {
  static final ModelDefinition<GenNestedScope> definition =
      ModelDefinition<GenNestedScope>(
        table: 'gen_notes',
        factory: GenNestedScope.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
        globalScopes: [
          (q) => q.where('tenant_id', 1).scope('pick', ['k', 2]),
        ],
        scopes: {'pick': _pickScope()},
        relations: _relations(),
      );
  @override
  ModelDefinition<GenNestedScope> get modelDefinition =>
      GenNestedScope.definition;
}

final class GenOrFirstScope extends Model {
  static final ModelDefinition<GenOrFirstScope> definition =
      ModelDefinition<GenOrFirstScope>(
        table: 'gen_notes',
        factory: GenOrFirstScope.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
        globalScopes: [(q) => q.orWhere('tenant_id', 3)],
        scopes: {'pick': _pickScope()},
        relations: _relations(),
      );
  @override
  ModelDefinition<GenOrFirstScope> get modelDefinition =>
      GenOrFirstScope.definition;
}

final class GenScoped extends Model {
  static final ModelDefinition<GenScoped> definition =
      ModelDefinition<GenScoped>(
        table: 'gen_notes',
        factory: GenScoped.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
        globalScopes: [(q) => q.where('tenant_id', 1)],
        scopes: {'pick': _pickScope()},
        relations: _relations(),
      );
  @override
  ModelDefinition<GenScoped> get modelDefinition => GenScoped.definition;
}

final class GenNamed extends Model {
  static final ModelDefinition<GenNamed> definition = ModelDefinition<GenNamed>(
    table: 'gen_notes',
    factory: GenNamed.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    namedGlobalScopes: {'tenant': (q) => q.where('tenant_id', 2)},
    scopes: {'pick': _pickScope()},
    relations: _relations(),
  );
  @override
  ModelDefinition<GenNamed> get modelDefinition => GenNamed.definition;
}

final class GenOrScope extends Model {
  static final ModelDefinition<GenOrScope> definition =
      ModelDefinition<GenOrScope>(
        table: 'gen_notes',
        factory: GenOrScope.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
        globalScopes: [
          (q) => q.where('tenant_id', 1).orWhere('kind', 'public'),
        ],
        scopes: {'pick': _pickScope()},
        relations: _relations(),
      );
  @override
  ModelDefinition<GenOrScope> get modelDefinition => GenOrScope.definition;
}

final class GenSoft extends Model {
  static final ModelDefinition<GenSoft> definition = ModelDefinition<GenSoft>(
    table: 'gen_notes',
    factory: GenSoft.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    scopes: {'pick': _pickScope()},
    relations: _relations(),
  );
  @override
  ModelDefinition<GenSoft> get modelDefinition => GenSoft.definition;
}

final class GenPlain extends Model {
  static final ModelDefinition<GenPlain> definition = ModelDefinition<GenPlain>(
    table: 'gen_notes',
    factory: GenPlain.new,
    guarded: [],
    timestamps: false,
    scopes: {'pick': _pickScope()},
    relations: _relations(),
  );
  @override
  ModelDefinition<GenPlain> get modelDefinition => GenPlain.definition;
}
