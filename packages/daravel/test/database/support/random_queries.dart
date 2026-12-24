import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/group_limit.dart';

/// The connections the random queries run on, one for each dialect.
DatabaseManager fourDialects() => DatabaseManager(
  const DatabaseConfig(
    defaultConnection: 'sqlite',
    connections: {
      'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      'postgres': ConnectionConfig(driver: 'pgsql', database: 'd'),
      'mysql': ConnectionConfig(driver: 'mysql', database: 'd'),
      'mariadb': ConnectionConfig(driver: 'mariadb', database: 'd'),
    },
  ),
);

/// Builds a query from [rolls], the choices of its shape: the same ones give
/// the same shape, and one of them changed gives a query that differs in
/// little. The values come from a count that never repeats, so bindings of
/// another query show.
final class RandomQuery {
  RandomQuery(this.db, this.connection, this.rolls, this._value);

  final DatabaseManager db;
  final String connection;
  final List<int> rolls;
  int _value;
  int _at = 0;

  int _roll(int sides) => rolls[_at++ % rolls.length] % sides;
  bool _one(int of) => _roll(of) == 0;
  T _of<T>(List<T> choices) => choices[_roll(choices.length)];

  // A tenant's schema, a prefix and names that run into each other.
  static const _tables = [
    'notes', 'note', 'tenant_1.notes', 'tenant_2.notes', 'app_notes', //
    'notes as n', 'notes as m',
  ];
  static const _columns = [
    'id', 'i', 'd', 'notes.id', 'n.id', 'tenant_id', 'title', 'deleted_at', //
    'meta->a', 'meta->a->b', 'meta->a[0]',
  ];
  static const _plain = ['id', 'i', 'tenant_id', 'title', 'n.id', 'notes.id'];
  static const _operators = [
    '=', '!=', '<>', '<', '<=', '>', '>=', 'like', 'LIKE', 'not like', //
    'ilike', 'regexp', '&',
  ];

  String get _table => _of(_tables);
  String get _column => _of(_columns);
  String get _operator => _of(_operators);
  String get _name => _of(_plain);

  Object? _any() {
    final n = _value++;
    return switch (_roll(9)) {
      0 || 1 || 2 => n,
      3 || 4 => 'v$n',
      5 => n.isEven,
      6 => n + 0.5,
      7 => DateTime.fromMillisecondsSinceEpoch(n * 1000, isUtc: true),
      _ => null,
    };
  }

  int _number() => _value++;

  List<Object?> _values() => [
    for (var i = _of(const [0, 1, 1, 2, 3, 4, 11, 12, 99, 150]); i > 0; i--)
      _value++,
  ];

  RawExpression _raw() => switch (_roll(5)) {
    0 => const RawExpression('count(*)'),
    1 => const RawExpression('now()'),
    2 => RawExpression('abs(?)', [_value++]),
    3 => RawExpression('coalesce(?, ?)', [_value++, _value++]),
    // Another text each time, with the same place in the query.
    _ => RawExpression('${_value++} + 1'),
  };

  Object _nameOrRaw() => _one(8) ? _raw() : _column;

  QueryBuilder query([int depth = 0]) {
    final q = db.table(_table, connection: connection);
    if (_one(6)) {
      q.from(_of(const ['notes', 'users']), alias: _of(const ['n', 'u']));
    }
    if (depth < 2 && _one(20)) {
      q.fromSub(query(depth + 1), _of(const ['s', 't']));
    }
    for (var i = _of(const [0, 0, 0, 1, 2]); i > 0; i--) {
      _select(q, depth);
    }
    if (_one(8)) {
      q.distinct();
    }
    for (var i = _of(const [0, 0, 0, 0, 1, 2]); i > 0; i--) {
      _join(q, depth);
    }
    for (var i = _of(const [0, 1, 1, 2, 3]); i > 0; i--) {
      _where(q, depth);
    }
    if (_one(8)) {
      q.groupBy([for (var i = _roll(2) + 1; i > 0; i--) _nameOrRaw()]);
    }
    for (var i = _of(const [0, 0, 0, 0, 1, 2, 2]); i > 0; i--) {
      switch (_roll(4)) {
        case 0:
          q.having(_column, _operator, _any(), _of(const ['AND', 'OR']));
        case 1:
          q.orHaving(_nameOrRaw(), _operator, _any());
        case 2:
          q.havingRaw('count(*) > ?', [_number()]);
        default:
          q.orHavingRaw('count(*) > 1');
      }
    }
    for (var i = _of(const [0, 0, 1, 1, 2]); i > 0; i--) {
      switch (_roll(10)) {
        case 0:
          q.orderByRaw('abs(id - ?) desc', [_number()]);
        case 1:
          q.inRandomOrder();
        case 2:
          q.latest();
        case 3:
          q.oldest(_name);
        case 4:
          q.reorder(_name, _of(const ['asc', 'desc']));
        default:
          q.orderBy(_nameOrRaw(), _of(const ['asc', 'desc', 'DESC']));
      }
    }
    switch (_roll(6)) {
      case 0 || 1:
        q.limit(_number() + 1);
      case 2:
        q.limit(_number() + 1).offset(_number() + 1);
      case 3:
        q.offset(_number() + 1);
      case 4:
        q.forPage(_roll(3) + 1, 15);
    }
    switch (_roll(10)) {
      case 0:
        q.lockForUpdate();
      case 1:
        q.sharedLock();
    }
    if (depth < 2 && _one(20)) {
      q.union(query(depth + 1), all: _one(2));
    }
    if (_one(10)) {
      q.ast.aggregate = AggregateClause(
        _of(const ['count', 'sum', 'max']),
        _one(3) ? '*' : _nameOrRaw(),
      );
    }
    if (depth == 0 && _one(25)) {
      q.ast
        ..groupLimit = GroupLimit(
          partition: _of(const ['tenant_id', 'note_id']),
          table: 'notes',
          key: 'notes.id',
          limit: _one(4) ? null : _number() + 1,
          offset: _one(2) ? null : _number() + 1,
        )
        ..limit = null
        ..offset = null;
    }
    return _one(30) ? q.clone() : q;
  }

  void _select(QueryBuilder q, int depth) {
    switch (_roll(8)) {
      case 0:
        q.selectRaw('price * ? as total', [_number()]);
      case 1 when depth < 2:
        q.selectSub(query(depth + 1), _of(const ['s', 'total']));
      case 2 when depth < 2:
        q.selectSub(query(depth + 1), _of(const ['s', 'has']), exists: true);
      case 3:
        q.select([_nameOrRaw(), _column]);
      case 4:
        q.addSelect([
          _of(const ['notes.*', '*', 'id as key', 'title as key']),
        ]);
      default:
        q.addSelect([_column]);
    }
  }

  void _join(QueryBuilder q, int depth) {
    final table = _of(const [
      'users',
      'users as u',
      'users as v',
      'tenant_1.users',
    ]);
    switch (_roll(8)) {
      case 0:
        q.leftJoin(table, _name, _operator, _name);
      case 1:
        q.rightJoin(table, _name, '=', _name);
      case 2:
        q.crossJoin(table);
      case 3 when depth < 2:
        q.joinSub(
          query(depth + 1),
          _of(const ['j', 'k']),
          _name,
          _operator,
          _name,
          type: _of(JoinType.values),
        );
      case 4:
        q.join(table, (JoinBuilder on) {
          on.on(_name, _operator, _name);
          switch (_roll(4)) {
            case 0:
              on.orOn(_name, '=', _name);
            case 1:
              on.on(_name, '=', _name);
            case 2:
              on.where(_name, _operator, _number());
          }
        });
      case 5:
        q.join(table, _raw(), '=', _name);
      default:
        q.join(table, _name, '=', _name);
    }
  }

  void _where(QueryBuilder q, int depth) {
    final or = _one(4);
    final boolean = or ? 'OR' : 'AND';
    switch (_roll(30)) {
      case 0 || 1 || 2 || 3 || 4 || 5:
        q.where(_column, _operator, _number(), boolean);
      case 6 || 7:
        q.where(_column, '=', _any(), boolean);
      case 8:
        q.where(_raw(), _operator, _number(), boolean);
      case 9:
        q.where(_column, _operator, _raw(), boolean);
      case 10 when depth < 2:
        q.ast.wheres.add(
          BasicWhere(_column, '=', query(depth + 1).ast, boolean: boolean),
        );
      case 11 || 12 || 13:
        q.whereIn(_column, _values(), not: _one(3), boolean: boolean);
      case 14 when depth < 2:
        q.whereIn(_name, query(depth + 1), not: _one(3), boolean: boolean);
      case 15 || 16:
        q.whereNull(_column, not: _one(2), boolean: boolean);
      case 17:
        final not = _one(2);
        q.whereBetween(_column, _any(), _any(), not: not, boolean: boolean);
      case 18:
        q.whereColumn(_column, _operator, _column, boolean);
      case 19 when depth < 2:
        final not = _one(2);
        q.whereExists(query(depth + 1), not: not, boolean: boolean);
      case 20 || 21 when depth < 3:
        final nested = _one(3) ? q.whereNot : q.whereNested;
        nested((inner) {
          for (var i = _roll(3); i > 0; i--) {
            _where(inner, depth + 1);
          }
        }, boolean);
      case 22:
        q.whereRaw(_of(const ['a > ?', 'b > ? -- ?']), [_number()], boolean);
      case 23:
        q.whereRaw(_of(const ['', 'a is null', "a = 'x'"]), const [], boolean);
      case 24:
        q.whereLike(
          _name,
          'A%${_number()}_',
          caseSensitive: _one(2),
          not: _one(2),
          boolean: boolean,
        );
      case 25:
        final date = _of(const [0, 1, 2]);
        switch (date) {
          case 0:
            q.whereDate(_name, _operator, '2026-01-${_number()}');
          case 1:
            q.orWhereYear(_name, _operator, _number());
          default:
            q.whereMonth(_name, _operator, _number());
        }
      case 26:
        q.whereToday(_of(const ['id', 'title']));
      case 27:
        q.whereJsonContains(_column, switch (_roll(4)) {
          0 => _number(),
          1 => [_number(), _number()],
          2 => {'k': _number()},
          _ => 'x${_number()}',
        }, not: _one(2));
      case 28:
        q.whereJsonLength(_column, _operator, _number());
      case 29:
        q.whereAny([_name, _name], _operator, _number());
      default:
        q.ast.wheres.add(
          BasicWhere(
            _name,
            'LIKE',
            'v${_number()}!%',
            boolean: boolean,
            escaped: _one(2),
          ),
        );
    }
  }
}
