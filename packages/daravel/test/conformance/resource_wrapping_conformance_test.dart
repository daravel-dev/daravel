@Tags(['conformance'])
library;

import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a resource answers with and without a wrapper, and with data beside
/// it. Derived by hand from laravel/framework v12.75.0:
///
/// - `Http/Resources/Json/ResourceResponse.php` 66–72: `wrap()` puts the item
///   under the wrapper, or under `$this->wrapper() ?? 'data'` when there is
///   data beside it, and then merges `with()` and `additional()`.
/// - Lines 81–88, `haveDefaultWrapperAndDataIsUnwrapped`: an item that has
///   the wrapper's name as a member gets no wrapper.
/// - Lines 98–103, `haveAdditionalInformationAndDataIsUnwrapped`: `with()` or
///   `additional()` is not empty, and there is no wrapper (whatever the item
///   has) or the item does not have it as a member.
void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  /// The wrapper, the item, `with()`, `additional()` and the body.
  const answers = <(String?, _Json, _Json, _Json, Object)>[
    // Without a wrapper: bare, until there is data beside it.
    (null, {'n': 1}, {}, {}, {'n': 1}),
    (
      null,
      {'n': 1},
      {},
      {'version': 1},
      {
        'data': {'n': 1},
        'version': 1,
      },
    ),
    (
      null,
      {'n': 1},
      {'version': 1},
      {},
      {
        'data': {'n': 1},
        'version': 1,
      },
    ),
    // The item keeps its own member of that name.
    (
      null,
      {'n': 1},
      {},
      {'n': 2},
      {
        'data': {'n': 1},
        'n': 2,
      },
    ),
    // One that has `data` itself is no exception.
    (null, {'n': 1, 'data': 5}, {}, {}, {'n': 1, 'data': 5}),
    (
      null,
      {'n': 1, 'data': 5},
      {},
      {'version': 1},
      {
        'data': {'n': 1, 'data': 5},
        'version': 1,
      },
    ),
    // With a wrapper: under it, unless the item has a member of its name.
    (
      'data',
      {'n': 1},
      {},
      {'version': 1},
      {
        'data': {'n': 1},
        'version': 1,
      },
    ),
    (
      'data',
      {'n': 1, 'data': 5},
      {},
      {'version': 1},
      {'n': 1, 'data': 5, 'version': 1},
    ),
    (
      'items',
      {'n': 1, 'data': 5},
      {},
      {'version': 1},
      {
        'items': {'n': 1, 'data': 5},
        'version': 1,
      },
    ),
    (
      'items',
      {'n': 1, 'items': 5},
      {},
      {'version': 1},
      {'n': 1, 'items': 5, 'version': 1},
    ),
  ];

  for (final (wrapper, item, meta, additional, body) in answers) {
    test(
      'wrapper $wrapper: $item, with $meta, additional $additional',
      () async {
        ResourceWrapping.key = wrapper;
        final resource = _Item(item, meta).additional(additional);
        expect(await _bodyOf(resource), body);
      },
    );
  }

  test('a list without a wrapper goes under `data` in the same way', () async {
    ResourceWrapping.disable();
    ResourceCollection<_Json> list() => JsonResource.collection([
      {'n': 1},
    ], (_Json item) => _Item(item, const {}));
    expect(await _bodyOf(list()), [
      {'n': 1},
    ]);
    expect(await _bodyOf(list().additional({'version': 1})), {
      'data': [
        {'n': 1},
      ],
      'version': 1,
    });
  });

  // `$with` is counted as `with()` returns it, so a condition in it does not
  // move the item from one place to the other.
  test('an entry of with() that is left out still counts', () async {
    ResourceWrapping.disable();
    final resource = _Item(const {'n': 1}, const {'version': missing});
    expect(await _bodyOf(resource), {
      'data': {'n': 1},
    });
  });
}

typedef _Json = Map<String, Object?>;

Future<Object?> _bodyOf(Responsable resource) async =>
    jsonDecode(await resource.toResponse(Request.fake()).bodyText());

final class _Item extends JsonResource<_Json> {
  _Item(super.resource, this.meta);

  final _Json meta;

  @override
  Map<String, Object?> toArray(Request? request) => resource;

  @override
  Map<String, Object?> withMeta(Request? request) => meta;
}
