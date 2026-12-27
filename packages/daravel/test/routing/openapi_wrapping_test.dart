import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class _NumberResource extends JsonResource<int> {
  _NumberResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}

/// The OpenAPI document names the members that the answers have, whatever
/// `ResourceWrapping` says of the rows.
void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  const number = <String, Object?>{
    'type': 'object',
    'required': ['n'],
    'properties': {
      'n': {'type': 'integer'},
    },
  };
  final answers = <ResponseShape, Responsable Function()>{
    .item: () => _NumberResource(1),
    .collection: () => JsonResource.collection([1, 2], _NumberResource.new),
    .paginated: () => JsonResource.collection(
      LengthAwarePaginator<int>(
        items: [1, 2],
        total: 3,
        perPage: 2,
        currentPage: 1,
      ),
      _NumberResource.new,
    ),
  };

  for (final MapEntry(key: shape, value: answer) in answers.entries) {
    for (final wrapper in ['data', 'items', null]) {
      test('${shape.name} under ${wrapper ?? 'no key'}', () async {
        wrapper == null
            ? ResourceWrapping.disable()
            : ResourceWrapping.wrap(wrapper);
        final app = Application.configure()
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withRouting(
              api: (router) => router
                  .get('/numbers', (_) => answer())
                  .returns(number, shape: shape),
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        final body = jsonDecode(
          (await TestClient(app).get('/api/numbers')).body,
        );
        final document = jsonDecode(
          jsonEncode(buildOpenApi(app.router.routes)),
        ) as Map<String, Object?>;
        final schema = _at(document, [
          'paths', '/api/numbers', 'get', 'responses', '200', //
          'content', 'application/json', 'schema',
        ]);
        _expectSchema(body, schema! as Map<String, Object?>, r'$');
      });
    }
  }
}

Object? _at(Object? value, List<String> keys) =>
    keys.fold(value, (value, key) => (value as Map<String, Object?>?)?[key]);

/// Whether [value] is what [schema] says: the type, the members required and
/// those that it names, and nothing that it does not name.
void _expectSchema(Object? value, Map<String, Object?> schema, String path) {
  final types = switch (schema['type']) {
    final List<Object?> all => all,
    final one => [one],
  };
  final type = switch (value) {
    null => 'null',
    Map() => 'object',
    List() => 'array',
    int() => 'integer',
    bool() => 'boolean',
    _ => 'string',
  };
  expect(types, contains(type), reason: path);
  if (value is Map<String, Object?>) {
    final named = schema['properties'] as Map<String, Object?>? ?? const {};
    expect(
      value.keys,
      containsAll(schema['required'] as List<Object?>? ?? const []),
      reason: path,
    );
    expect(named.keys, containsAll(value.keys), reason: path);
    for (final MapEntry(:key, value: member) in value.entries) {
      _expectSchema(member, named[key]! as Map<String, Object?>, '$path.$key');
    }
  } else if (value is List<Object?>) {
    expect(value, isNotEmpty, reason: path);
    for (final (i, element) in value.indexed) {
      _expectSchema(
        element,
        schema['items']! as Map<String, Object?>,
        '$path[$i]',
      );
    }
  }
}
