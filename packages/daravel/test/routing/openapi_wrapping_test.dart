import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class _NumberResource extends JsonResource<int> {
  _NumberResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}

/// Members that are the names of wrappers too.
final class _OrderResource extends JsonResource<int> {
  _OrderResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {
    'n': resource,
    'items': [1, 2],
    'data': 'x',
  };
}

final class _NumberApi extends JsonApiResource<int> {
  _NumberApi(super.resource);

  @override
  String toType(Request? request) => 'numbers';

  @override
  String toId(Request? request) => '$resource';

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}

/// The OpenAPI document names the members that the answers have, whatever
/// `ResourceWrapping` says of the rows.
void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  const integer = {'type': 'integer'};
  const string = {'type': 'string'};
  const number = <String, Object?>{
    'type': 'object',
    'required': ['n'],
    'properties': {'n': integer},
  };
  const order = <String, Object?>{
    'type': 'object',
    'required': ['n', 'items', 'data'],
    'properties': {
      'n': integer,
      'items': {'type': 'array', 'items': integer},
      'data': string,
    },
  };
  const numberApi = <String, Object?>{
    'type': 'object',
    'required': ['id', 'type', 'attributes'],
    'properties': {'id': string, 'type': string, 'attributes': number},
  };
  Object paginated() => LengthAwarePaginator<int>(
    items: [1, 2],
    total: 3,
    perPage: 2,
    currentPage: 1,
  );
  Object simplePaginated() => SimplePaginator<int>(
    items: [1, 2],
    perPage: 2,
    currentPage: 1,
    hasMorePages: true,
  );
  Object cursorPaginated() => CursorPaginator<int>(
    items: [1, 2],
    perPage: 2,
    nextCursor: const Cursor({'id': 2}),
    previousCursor: null,
  );
  ResourceCollection<int> rows(Object items) =>
      JsonResource.collection(items, _NumberResource.new);
  Object apiRows(Object items) =>
      JsonApiResource.collection(items, _NumberApi.new);
  const jsonApi = 'application/vnd.api+json';
  // The whole body of an answer with a version beside its data.
  Map<String, Object?> versioned(Map<String, Object?> data) {
    final key = ResourceWrapping.key ?? 'data';
    return {
      'type': 'object',
      'required': [key, 'version'],
      'properties': {key: data, 'version': integer},
    };
  }

  final routes =
      <String, (Object? Function(), RouteEntry Function(RouteEntry))>{
        'an item': (() => _NumberResource(1), (r) => r.returns(number)),
        'a list': (
          () => rows([1, 2]),
          (r) => r.returns(number, shape: .collection),
        ),
        'a page': (
          () => rows(paginated()),
          (r) => r.returns(number, shape: .paginated),
        ),
        'a simple page': (
          () => rows(simplePaginated()),
          (r) => r.returns(number, shape: .simplePaginated),
        ),
        'a page by cursor': (
          () => rows(cursorPaginated()),
          (r) => r.returns(number, shape: .cursorPaginated),
        ),
        'an item with more beside it': (
          () => _NumberResource(1).additional({'version': 1}),
          (r) => r.returns(versioned(number), shape: .raw),
        ),
        'a list with more beside it': (
          () => rows([1, 2]).additional({'version': 1}),
          (r) => r.returns(
            versioned({'type': 'array', 'items': number}),
            shape: .raw,
          ),
        ),
        'an item with members of these names': (
          () => _OrderResource(1),
          (r) => r.returns(order),
        ),
        'such an item by its name': (
          () => _OrderResource(1),
          (r) => r.returns(const {r'$ref': '#/components/schemas/Order'}),
        ),
        'such an item or null': (
          () => _OrderResource(1),
          (r) => r.returns(const {
            'oneOf': [
              {r'$ref': '#/components/schemas/Order'},
              {'type': 'null'},
            ],
          }),
        ),
        'null or such an item': (
          () => _OrderResource(1),
          (r) => r.returns(const {
            'anyOf': [
              {'type': 'null'},
              order,
            ],
          }, name: 'OrderOrNull'),
        ),
        'such an item or null by its name': (
          () => _OrderResource(1),
          (r) => r.returns(const {r'$ref': '#/components/schemas/OrderOrNull'}),
        ),
        'a list of such items': (
          () => JsonResource.collection([1, 2], _OrderResource.new),
          (r) => r.returns(order, name: 'Order', shape: .collection),
        ),
        'a JSON:API item': (
          () => _NumberApi(1),
          (r) => r.returns(numberApi, contentType: jsonApi),
        ),
        'a JSON:API list': (
          () => apiRows([1, 2]),
          (r) => r.returns(numberApi, shape: .collection, contentType: jsonApi),
        ),
        'a JSON:API page': (
          () => apiRows(paginated()),
          (r) => r.returns(numberApi, shape: .paginated, contentType: jsonApi),
        ),
        'a list as it is': (
          () => [1, 2],
          (r) => r.returns(integer, shape: .collection, raw: true),
        ),
        'a paginator as it is': (
          paginated,
          (r) => r.returns(integer, shape: .paginated, raw: true),
        ),
        'a simple paginator as it is': (
          simplePaginated,
          (r) => r.returns(integer, shape: .simplePaginated, raw: true),
        ),
        'a cursor paginator as it is': (
          cursorPaginated,
          (r) => r.returns(integer, shape: .cursorPaginated, raw: true),
        ),
      };

  test('two names for each other come to an end', () {
    final router = Router();
    for (final (name, other) in const [('One', 'Other'), ('Other', 'One')]) {
      router.get('/$name', (_) => null).returns({
        r'$ref': '#/components/schemas/$other',
      }, name: name);
    }
    final schema = _at(buildOpenApi(router.routes), [
      'paths', '/One', 'get', 'responses', '200', 'content', //
      'application/json', 'schema',
    ]);
    expect((schema! as Map<String, Object?>)['required'], ['data']);
  });

  for (final wrapper in ['data', 'items', null]) {
    group('under ${wrapper ?? 'no key'}:', () {
      late Application app;
      late Map<String, Object?> document;
      setUp(() async {
        wrapper == null
            ? ResourceWrapping.disable()
            : ResourceWrapping.wrap(wrapper);
        app = Application.configure()
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withRouting(
              api: (router) {
                for (final (n, (answer, returns)) in routes.values.indexed) {
                  returns(router.get('/$n', (_) => answer()));
                }
              },
            )
            .create();
        await app.boot();
        document = jsonDecode(
          jsonEncode(buildOpenApi(app.router.routes)),
        ) as Map<String, Object?>;
      });
      tearDown(() => app.shutdown());

      for (final (n, name) in routes.keys.indexed) {
        test(name, () async {
          final answer = await TestClient(app).get('/api/$n');
          final content =
              _at(document, [
                    'paths', '/api/$n', 'get', 'responses', '200', 'content', //
                  ])!
                  as Map<String, Object?>;
          expect(content.keys, [
            answer.headers['content-type']!.split(';').first,
          ]);
          _expectSchema(
            jsonDecode(answer.body),
            _at(content.values.single, ['schema'])! as Map<String, Object?>,
            r'$',
            document,
          );
        });
      }
    });
  }
}

Object? _at(Object? value, List<String> keys) =>
    keys.fold(value, (value, key) => (value as Map<String, Object?>?)?[key]);

/// Whether [value] is what [schema] says: the type, the members required and
/// those that it names, and nothing that it does not name.
void _expectSchema(
  Object? value,
  Map<String, Object?> schema,
  String path,
  Map<String, Object?> document,
) {
  if (schema[r'$ref'] case final String ref) {
    schema =
        _at(document, ref.split('/').skip(1).toList())! as Map<String, Object?>;
    return _expectSchema(value, schema, path, document);
  }
  if ((schema['oneOf'] ?? schema['anyOf']) case final List<Object?> variants) {
    schema = variants.cast<Map<String, Object?>>().singleWhere(
      (each) => (each['type'] == 'null') == (value == null),
    );
    return _expectSchema(value, schema, path, document);
  }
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
      _expectSchema(
        member,
        named[key]! as Map<String, Object?>,
        '$path.$key',
        document,
      );
    }
  } else if (value is List<Object?>) {
    expect(value, isNotEmpty, reason: path);
    for (final (i, element) in value.indexed) {
      _expectSchema(
        element,
        schema['items']! as Map<String, Object?>,
        '$path[$i]',
        document,
      );
    }
  }
}
