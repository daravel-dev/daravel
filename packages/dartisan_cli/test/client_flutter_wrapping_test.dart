import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

final class _NumberResource extends JsonResource<int> {
  _NumberResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}

/// Members that are the names of wrappers too, which [_OrderResource.short]
/// leaves out.
final class _OrderResource extends JsonResource<int> {
  _OrderResource(super.resource, {this.short = false, this.data = 'x'});

  final bool short;
  final Object? data;

  @override
  Map<String, Object?> toArray(Request? request) => {
    'n': resource,
    'status': 'paid',
    'items': when(!short, () => [1, 2]),
    'data': when(!short, () => data),
  };
}

/// Nothing but a member that is called like the wrapper, always.
final class _NoteResource extends JsonResource<Object?> {
  _NoteResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'data': resource};
}

/// An item of which every member is left out.
final class _EmptyResource extends JsonResource<int> {
  _EmptyResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {
    'n': when(false, () => resource),
  };
}

/// What is under that member has names of the item too.
final class _EventResource extends JsonResource<int> {
  _EventResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {
    'n': resource,
    'data': {'n': 2, 'at': 'noon'},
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

/// The generated client reads an answer where the server writes it, whatever
/// `ResourceWrapping` says and whether or not the route says that it is no
/// ordinary resource.
void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  const integer = {'type': 'integer'};
  const number = <String, Object?>{
    'type': 'object',
    'required': ['n'],
    'properties': {'n': integer},
  };
  const order = <String, Object?>{
    'type': 'object',
    'required': ['n'],
    'properties': {
      'n': integer,
      'status': {'type': 'string'},
      'items': {'type': 'array', 'items': integer},
      'data': {'type': 'string'},
    },
  };
  const note = <String, Object?>{
    'type': 'object',
    'properties': {
      'data': {
        'type': ['string', 'null'],
      },
      'by': {'type': 'string'},
    },
  };
  const numberApi = <String, Object?>{
    'type': 'object',
    'required': ['id', 'attributes'],
    'properties': {
      'id': {'type': 'string'},
      'attributes': {'title': 'Number', ...number},
    },
  };

  final page = LengthAwarePaginator<int>(
    items: [1, 2],
    total: 3,
    perPage: 2,
    currentPage: 1,
  );
  final simplePage = SimplePaginator<int>(
    items: [1, 2],
    perPage: 2,
    currentPage: 1,
    hasMorePages: true,
  );
  final cursorPage = CursorPaginator<int>(
    items: [1, 2],
    perPage: 2,
    nextCursor: const Cursor({'id': 2}),
    previousCursor: null,
  );
  Object rows(Object items) =>
      JsonResource.collection(items, _NumberResource.new);
  Object apiRows(Object items) =>
      JsonApiResource.collection(items, _NumberApi.new);

  // What a route returns, how it says so, and what the client makes of it.
  final cases =
      <String, (Object? Function(), RouteEntry Function(RouteEntry), Object?)>{
        'item': (
          () => _NumberResource(1),
          (r) => r.returns(number, name: 'Number'),
          1,
        ),
        // `additional()` goes beside it, also without a wrapper.
        'itemAndMore': (
          () => _NumberResource(1).additional({'version': 1}),
          (r) => r.returns(number, name: 'Number'),
          1,
        ),
        'itemAndItsName': (
          () => _NumberResource(1).additional({'n': 2}),
          (r) => r.returns(number, name: 'Number'),
          1,
        ),
        'list': (
          () => rows([1, 2]),
          (r) => r.returns(number, name: 'Number', shape: .collection),
          [1, 2],
        ),
        'listAndMore': (
          () => JsonResource.collection([
            1,
            2,
          ], _NumberResource.new).additional({'version': 1}),
          (r) => r.returns(number, name: 'Number', shape: .collection),
          [1, 2],
        ),
        'page': (
          () => rows(page),
          (r) => r.returns(number, name: 'Number', shape: .paginated),
          'page 1 of 2, 3 in all, then /?page=2: [1, 2]',
        ),
        'simplePage': (
          () => rows(simplePage),
          (r) => r.returns(number, name: 'Number', shape: .simplePaginated),
          'page 1, then /?page=2: [1, 2]',
        ),
        'cursorPage': (
          () => rows(cursorPage),
          (r) => r.returns(number, name: 'Number', shape: .cursorPaginated),
          'then ${cursorPage.nextCursor!.encode()}: [1, 2]',
        ),
        // Members that are called like the wrapper: `JsonResource` adds none.
        'order': (
          () => _OrderResource(1),
          (r) => r.returns(order, name: 'Order'),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        'orderByName': (
          () => _OrderResource(1),
          (r) => r.returns(const {r'$ref': '#/components/schemas/Order'}),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        // One that can be null, itself or by its name.
        'maybeOrder': (
          () => _OrderResource(1),
          (r) => r.returns(const {
            'oneOf': [
              {r'$ref': '#/components/schemas/Order'},
              {'type': 'null'},
            ],
          }),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        'orderOrNull': (
          () => _OrderResource(1),
          (r) => r.returns(const {
            'anyOf': [
              {'type': 'null'},
              order,
            ],
          }, name: 'OrderOrNull'),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        'orderOrNullByName': (
          () => _OrderResource(1),
          (r) => r.returns(const {r'$ref': '#/components/schemas/OrderOrNull'}),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        'shortOrder': (
          () => _OrderResource(1, short: true),
          (r) => r.returns(order, name: 'Order'),
          [1, null, null],
        ),
        'orderAndMore': (
          () => _OrderResource(1).additional({'status': 'ok', 'version': 1}),
          (r) => r.returns(order, name: 'Order'),
          [
            1,
            [1, 2],
            'x',
          ],
        ),
        'shortOrderAndMore': (
          () => _OrderResource(
            1,
            short: true,
          ).additional({'status': true, 'message': 'ok'}),
          (r) => r.returns(order, name: 'Order'),
          [1, null, null],
        ),
        'orderByHand': (
          () => {
            'data': {'n': 1, 'data': 'x'},
          },
          (r) => r.returns(order, name: 'Order'),
          [1, null, 'x'],
        ),
        'orderWithoutData': (
          () => _OrderResource(1, data: null),
          (r) => r.returns(order, name: 'Order'),
          [
            1,
            [1, 2],
            null,
          ],
        ),
        'noOrder': (
          () => {'data': null},
          (r) => r.returns({
            ...order,
            'type': ['object', 'null'],
          }, name: 'MaybeOrder'),
          null,
        ),
        'orders': (
          () => JsonResource.collection([1], _OrderResource.new),
          (r) => r.returns(order, name: 'Order', shape: .collection),
          [
            [
              1,
              [1, 2],
              'x',
            ],
          ],
        ),
        'note': (
          () => _NoteResource('x'),
          (r) => r.returns(const {
            'type': 'object',
            'properties': {
              'data': {
                'type': ['string', 'null'],
              },
            },
          }, name: 'Note'),
          'x',
        ),
        'emptyNote': (
          () => _NoteResource(null),
          (r) => r.returns(const {r'$ref': '#/components/schemas/Note'}),
          [null],
        ),
        'noteAndMore': (
          () => _NoteResource('x').additional({'version': 1}),
          (r) => r.returns(const {r'$ref': '#/components/schemas/Note'}),
          'x',
        ),
        // Its other member is left out.
        'signedNote': (
          () => _NoteResource('x'),
          (r) => r.returns(note, name: 'SignedNote'),
          'x',
        ),
        'event': (
          () => _EventResource(1),
          (r) => r.returns(const {
            'type': 'object',
            'required': ['n', 'data'],
            'properties': {
              'n': integer,
              'data': {'type': 'object'},
            },
          }, name: 'Event'),
          [
            1,
            {'n': 2, 'at': 'noon'},
          ],
        ),
        // One that leaves out a member which is a name under `data`.
        'meeting': (
          () => _EventResource(1),
          (r) => r.returns(const {
            'type': 'object',
            'required': ['n'],
            'properties': {
              'n': integer,
              'at': {'type': 'string'},
              'data': {'type': 'object'},
            },
          }, name: 'Meeting'),
          [
            1,
            {'n': 2, 'at': 'noon'},
          ],
        ),
        // Nothing of it is required and `data` is left out, so that its
        // wrapper has as many of the names as it has.
        'post': (
          () => _NumberResource(5),
          (r) => r.returns(const {
            'type': 'object',
            'properties': {
              'n': integer,
              'data': {'type': 'string'},
            },
          }, name: 'Post'),
          [5, null],
        ),
        // The same with nothing in it.
        'emptyPost': (
          () => _EmptyResource(5),
          (r) => r.returns(const {r'$ref': '#/components/schemas/Post'}),
          [null, null],
        ),
        // That it always has `data` says that this is no wrapper.
        'signedEvent': (
          () => _NoteResource({'at': 'noon'}),
          (r) => r.returns(const {
            'type': 'object',
            'required': ['data'],
            'properties': {
              'data': {'type': 'object'},
              'by': {'type': 'string'},
            },
          }, name: 'SignedEvent'),
          {'at': 'noon'},
        ),
        // Never wrapped under `data`, whatever it has there.
        'deepNote': (
          () => _NoteResource({'data': 1}),
          (r) => r.returns(const {
            'type': 'object',
            'properties': {
              'data': {'type': 'object'},
            },
          }, name: 'DeepNote'),
          {'data': 1},
        ),
        // JSON:API and a paginator have `data`, whatever the wrapper is.
        'api': (
          () => _NumberApi(1),
          (r) => r.returns(numberApi, name: 'NumberApi'),
          1,
        ),
        // Its links and meta are beside `data` as well as in it.
        'apiAndMore': (
          () => _NumberApi(1).additional({
            'links': {'self': '/'},
            'meta': {'version': 1},
          }),
          (r) => r.returns({
            ...numberApi,
            'properties': const {
              'id': {'type': 'string'},
              'attributes': {'title': 'Number', ...number},
              'links': {'type': 'object'},
              'meta': {'type': 'object'},
            },
          }, name: 'LinkedApi'),
          1,
        ),
        'apiList': (
          () => apiRows([1, 2]),
          (r) => r.returns(numberApi, name: 'NumberApi', shape: .collection),
          [1, 2],
        ),
        'apiPage': (
          () => apiRows(page),
          (r) => r.returns(numberApi, name: 'NumberApi', shape: .paginated),
          'page 1 of 2, 3 in all, then /?page=2: [1, 2]',
        ),
        'plainPage': (
          () => page,
          (r) => r.returns(integer, shape: .paginated),
          'page 1 of 2, 3 in all, then /?page=2: [1, 2]',
        ),
        'plainSimplePage': (
          () => simplePage,
          (r) => r.returns(integer, shape: .simplePaginated),
          'page 1, then /?page=2: [1, 2]',
        ),
        'plainCursorPage': (
          () => cursorPage,
          (r) => r.returns(integer, shape: .cursorPaginated),
          'then ${cursorPage.nextCursor!.encode()}: [1, 2]',
        ),
      };
  // Without a wrapper: `data` is the item's, also when its schema forgets it.
  final bare = <String, Object?>{
    'bareText': 'x',
    'bareObject': {'n': 2},
    'bareNull': null,
  };
  for (final MapEntry(key: name, value: data) in bare.entries) {
    cases[name] = (
      () => _OrderResource(1, data: data),
      (r) => r.returns(const {
        'type': 'object',
        'required': ['n', 'status'],
        'properties': {
          'n': integer,
          'status': {'type': 'string'},
        },
      }, name: 'Payment'),
      [1, 'paid'],
    );
  }
  // The same from a route that says it, and a list, which has to say it.
  RouteEntry say(RouteEntry route, {String? contentType, bool raw = false}) {
    final RouteResponse(:schema, :name, :shape) = route.declaredResponse!;
    return route.returns(
      schema,
      name: name,
      shape: shape,
      contentType: contentType,
      raw: raw,
    );
  }

  for (final MapEntry(key: name, value: (answer, returns, told))
      in cases.entries.toList()) {
    if (name.startsWith('api')) {
      cases['${name}Said'] = (
        answer,
        (r) => say(returns(r), contentType: 'application/vnd.api+json'),
        told,
      );
    } else if (name.startsWith('plain')) {
      cases['${name}Said'] = (answer, (r) => say(returns(r), raw: true), told);
    }
  }
  cases['plainListSaid'] = (
    () => [1, 2],
    (r) => r.returns(integer, shape: .collection, raw: true),
    [1, 2],
  );

  test('an answer is read where the server writes it', () async {
    final functions = StringBuffer();
    final calls = StringBuffer();
    final expected = <String, Object?>{};
    late GeneratedClient client;
    for (final wrapper in ['data', 'items', r"it's $1", null]) {
      wrapper == null
          ? ResourceWrapping.disable()
          : ResourceWrapping.wrap(wrapper);
      final app = Application.configure()
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (router) {
              for (final MapEntry(key: name, value: (answer, returns, _))
                  in cases.entries) {
                returns(router.get('/$name', (_) => answer()).name(name));
              }
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      client = generateClient(
        routesUnder(app.router.routes, '/api'),
        packageName: 'app_client',
        baseUrl: 'http://127.0.0.1:8000',
      );
      final api = client.files['lib/src/api.dart']!;
      for (final MapEntry(key: name, value: (_, _, told)) in cases.entries) {
        if (wrapper != null && bare.containsKey(name)) {
          continue;
        }
        // What the method makes of the decoded body.
        final convert = RegExp(
          '> $name\\([^]*?final json = [^;]*;\\s*return ([^;]*);',
        ).firstMatch(api)![1]!;
        final answer = await app.handle(Request.fake(path: '/api/$name'));
        final body = await answer.bodyText();
        final n = expected.length;
        functions.write('Object? f$n(Object? json) => $convert;\n');
        calls.write('    told(f$n, ${_literal(body)}),\n');
        expected['$name under $wrapper'] = told;
      }
    }

    final runtime = client.files['lib/src/runtime.dart']!;
    final models = client.files['lib/src/models.dart']!;
    final dir = Directory.systemTemp.createTempSync('client_wrapping');
    addTearDown(() => deleteTempDirectory(dir));
    final script = File(p.join(dir.path, 'main.dart'))
      ..writeAsStringSync('''
import 'dart:convert';

${runtime.substring(runtime.indexOf("/// A page from Laravel's `paginate()`"), runtime.indexOf('/// When and how often a request is sent again'))}
${models.replaceAll(RegExp(r"^import .*;$", multiLine: true), '')}
$functions
Object? told(Object? Function(Object? json) read, String body) {
  try {
    return tell(read(jsonDecode(body)));
  } catch (error) {
    return 'THROWS \$error'.split('\\n').first;
  }
}

Object? tell(Object? answer) => switch (answer) {
  Number(:final n) => n,
  NumberApi(:final attributes) => attributes.n,
  LinkedApi(:final attributes) => attributes.n,
  Payment(:final n, :final status) => [n, status],
  Order(:final n, :final items, :final data) => [n, items, data],
  OrderOrNull(:final n, :final items, :final data) => [n, items, data],
  Note(data: null) => [null],
  Note(:final data) => data,
  SignedNote(:final data) => data,
  Event(:final n, :final data) => [n, data],
  Meeting(:final n, :final data) => [n, data],
  Post(:final n, :final data) => [n, data],
  DeepNote(:final data) => data,
  SignedEvent(:final data) => data,
  List() => [for (final each in answer) tell(each)],
  ApiPage(:final items) =>
    'page \${answer.currentPage} of \${answer.lastPage}, \${answer.total} in '
        'all, then \${answer.nextPageUrl}: \${tell(items)}',
  SimplePage(:final items) =>
    'page \${answer.currentPage}, then \${answer.nextPageUrl}: \${tell(items)}',
  CursorPage(:final items) => 'then \${answer.nextCursor}: \${tell(items)}',
  _ => answer,
};

void main() {
  print(jsonEncode([
$calls  ]));
}
''');
    final result = await Process.run(Platform.resolvedExecutable, [
      script.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final read = Map.fromIterables(
      expected.keys,
      jsonDecode('${result.stdout}'.trim()) as List,
    );
    // All of them at once: a difference seldom comes alone.
    expect([
      for (final MapEntry(key: name, value: told) in expected.entries)
        if (jsonEncode(read[name]) != jsonEncode(told))
          '$name: ${jsonEncode(read[name])}, not ${jsonEncode(told)}',
    ], isEmpty);
  });
}

String _literal(String text) =>
    "'${text.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll(r'$', r'\$')}'";
