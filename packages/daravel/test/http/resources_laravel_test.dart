import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Where a resource differed from Laravel's `ConditionallyLoadsAttributes`
/// and `PaginatedResourceResponse`.
final class _Pen extends Model {
  static final ModelDefinition<_Pen> definition = ModelDefinition<_Pen>(
    table: 'pens',
    factory: _Pen.new,
    guarded: [],
    relations: {
      'owner': () => BelongsTo<_Pen>(() => _Pen.definition),
      'caps': () => HasMany<_Pen>(() => _Pen.definition, foreignKey: 'pen_id'),
    },
  );
  @override
  ModelDefinition<_Pen> get modelDefinition => definition;
}

final class _Resource extends JsonResource<Object?> {
  _Resource(this.build, [super.resource]);

  final Map<String, Object?> Function(_Resource it) build;

  @override
  Map<String, Object?> toArray(Request? request) => build(this);
}

void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  Map<String, Object?> resolved(
    Map<String, Object?> Function(_Resource it) build, [
    Object? resource,
  ]) => _Resource(build, resource).resolve();

  group('a key given twice keeps the first value', () {
    test('of an entry and a merge, whichever comes first', () {
      expect(
        resolved(
          (it) => {
            'id': 1,
            'more': it.merge({'id': 2, 'name': 'merged'}),
            'name': 'later',
            'last': true,
          },
        ),
        {'id': 1, 'name': 'merged', 'last': true},
      );
    });

    test('of two merges, and of a merge in a merge', () {
      expect(
        resolved(
          (it) => {
            '1': it.mergeWhen(
              true,
              () => {
                'a': 1,
                '2': it.merge({'b': 1}),
              },
            ),
            '3': it.merge({'a': 2, 'b': 2, 'c': 2}),
          },
        ),
        {'a': 1, 'b': 1, 'c': 2},
      );
    });

    test('and its place', () {
      expect(
        resolved(
          (it) => {
            'b': 1,
            'more': it.merge({'a': 2, 'b': 2}),
            'c': 3,
          },
        ).keys,
        ['b', 'a', 'c'],
      );
    });

    test('an entry left out before a merge keeps the key out', () {
      expect(
        resolved(
          (it) => {
            'secret': it.when(false, () => 1),
            'more': it.merge({'secret': 2, 'a': 1}),
          },
        ),
        {'a': 1},
      );
      // Behind it, or inside a merge, one left out is not there at all.
      expect(
        resolved(
          (it) => {
            'more': it.merge({'x': it.when(false, () => 1), 'secret': 2}),
            'secret': it.when(false, () => 1),
            'x': 3,
          },
        ),
        {'secret': 2, 'x': 3},
      );
    });
  });

  test('whenLoaded does not call back for a loaded relation that is null', () {
    final pen = _Pen()
      ..setRelation('owner', null)
      ..setRelation('caps', <_Pen>[]);
    expect(
      resolved(
        (it) => {
          'owner': it.whenLoaded('owner', (owner) => (owner! as _Pen).key),
          'plain': it.whenLoaded('owner'),
          'caps': it.whenLoaded('caps', (caps) => (caps! as List<_Pen>).length),
          'other': it.whenLoaded('other', (_) => fail('it is not loaded')),
        },
        pen,
      ),
      {'owner': null, 'plain': null, 'caps': 0},
    );
  });

  test('wrap() names the rows of a page too', () {
    ResourceCollection<int> page() => JsonResource.collection<int>(
      LengthAwarePaginator<int>(
        items: [1],
        total: 1,
        perPage: 15,
        currentPage: 1,
      ),
      (item) => _Item(item),
    );
    Map<String, Object?> payload() =>
        page().toPayload() as Map<String, Object?>;
    expect(payload().keys, ['data', 'links', 'meta']);
    ResourceWrapping.wrap('items');
    expect(payload().keys, ['items', 'links', 'meta']);
    expect(payload()['items'], [
      {'n': 1},
    ]);
    expect((payload()['meta']! as Map<String, Object?>)['total'], 1);
    // Without a wrapper a page needs a key for its rows: `data`, as there.
    ResourceWrapping.disable();
    expect(payload().keys, ['data', 'links', 'meta']);
  });
}

final class _Item extends JsonResource<int> {
  _Item(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}
