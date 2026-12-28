import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A `BIGINT UNSIGNED` or a `BIT(64)` of MySQL from 2^63 up fits no `int` and
/// reads as a [BigInt]. The integers of PHP end there as well: mysqlnd gives
/// it as a string, and so Laravel answers it as one.
final class _Counter extends Model {
  static final ModelDefinition<_Counter> definition = ModelDefinition<_Counter>(
    table: 'counters',
    factory: _Counter.new,
    casts: {'cast': Cast.integer},
    accessors: {'more': (model) => model.getAttr<BigInt>('n') + BigInt.one},
    relations: {
      'parent': () =>
          BelongsTo<_Counter>(() => definition, foreignKey: 'parent_id'),
    },
  );

  @override
  ModelDefinition<_Counter> get modelDefinition => definition;
}

final class _CounterResource extends JsonResource<_Counter> {
  _CounterResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {
    'n': resource.getAttr<BigInt>('n'),
  };
}

final BigInt _most = BigInt.parse('18446744073709551615');
const String _json = '{"id":1,"n":"18446744073709551615"}';

String _body(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

_Counter _counter() => _Counter.definition.hydrate({'id': 1, 'n': _most});

void main() {
  test('a row above 2^63 - 1 has text in JSON', () {
    final row = {'id': 1, 'n': _most};
    expect(_body(Response.json(row)), _json);
    expect(_body(Response.json([row], phpCompatible: true)), '[$_json]');
    expect(Response.encodeJson([row]), '[$_json]');
    final page = SimplePaginator<Map<String, Object?>>(
      items: [row],
      perPage: 15,
      currentPage: 1,
      hasMorePages: false,
    );
    expect(_body(Response.json(page)), contains('"data":[$_json]'));
  });

  test('so has a model, whichever way it becomes JSON', () {
    expect(_counter().toJson(), {'id': 1, 'n': '$_most'});
    expect(jsonEncode(_counter()), _json);
    expect(jsonEncode(ModelCollection([_counter()])), '[$_json]');
    expect(_body(Response.json(_counter())), _json);
    expect(_body(Response.json([_counter()], phpCompatible: true)), '[$_json]');
    expect(
      jsonEncode(
        _counter()
          ..append(['more'])
          ..setRelation('parent', _counter()),
      ),
      '{"id":1,"n":"18446744073709551615","more":"18446744073709551616",'
      '"parent":$_json}',
    );
    expect(
      jsonEncode(_Counter.definition.hydrate({'cast': _most})),
      '{"cast":"18446744073709551615"}',
    );
  });

  test('and a resource', () {
    expect(
      _body(Response.json(_CounterResource(_counter()))),
      contains('{"n":"18446744073709551615"}'),
    );
  });
}
