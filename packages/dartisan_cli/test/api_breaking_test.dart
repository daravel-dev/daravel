import 'dart:convert';

import 'package:dartisan_cli/src/api_breaking.dart';
import 'package:test/test.dart';

typedef Json = Map<String, Object?>;

const Json string = {'type': 'string'};
const Json integer = {'type': 'integer'};

Json ref(String name) => {r'$ref': '#/components/schemas/$name'};

Json object(Json properties, [List<String> required = const []]) => {
  'type': 'object',
  'properties': properties,
  if (required.isNotEmpty) 'required': required,
};

Json answer(Object? schema, {String type = 'application/json'}) => {
  'description': 'ok',
  'content': {
    type: {'schema': schema},
  },
};

/// An operation; [body] and [ok] are schemas.
Json op({
  Object? body,
  Object? ok = const {'type': 'string'},
  Json? responses,
  List<Json>? parameters,
  Object? security,
  String? action,
}) => {
  'x-daravel-action': ?action,
  'security': ?security,
  'parameters': ?parameters,
  if (body != null)
    'requestBody': {
      'required': true,
      'content': {
        'application/json': {'schema': body},
      },
    },
  'responses': responses ?? {'200': answer(ok)},
};

Json api(Json paths, {Json schemas = const {}, Json? schemes}) => {
  'openapi': '3.1.0',
  'paths': paths,
  'components': {'schemas': schemas, 'securitySchemes': ?schemes},
};

/// As read from a file: no const maps shared by two documents.
Json fresh(Json document) => jsonDecode(jsonEncode(document)) as Json;

/// The findings between two documents, as the command prints them.
List<String> diff(Json old, Json now) => [
  for (final f in compareApis(fresh(old), fresh(now)).findings) '$f',
];

/// What neither document declares.
List<String> unseen(Json old, Json now) =>
    compareApis(fresh(old), fresh(now)).unseen;

/// A `POST /x` whose body goes from [old] to [now].
List<String> body(Json old, Json now, {Json schemas = const {}}) => [
  for (final line in diff(
    api({
      '/x': {'post': op(body: old)},
    }, schemas: schemas),
    api({
      '/x': {'post': op(body: now)},
    }, schemas: schemas),
  ))
    line.replaceFirst('POST /x: request body: ', ''),
];

/// A body field `f` whose schema goes from [old] to [now].
List<String> input(Json old, Json now) => [
  for (final line in body(object({'f': old}), object({'f': now})))
    line.replaceFirst('field "f" ', ''),
];

/// A `GET /x` whose 200 body goes from [old] to [now].
List<String> output(Json old, Json now, {Json was = const {}, Json? then}) => [
  for (final line in diff(
    api({
      '/x': {'get': op(ok: old)},
    }, schemas: was),
    api({
      '/x': {'get': op(ok: now)},
    }, schemas: then ?? was),
  ))
    line.replaceFirst('GET /x: response 200: ', ''),
];

/// A response field `f`, always present, whose schema goes from [old] to
/// [now].
List<String> field(Json old, Json now) => [
  for (final line in output(
    object({'f': old}, ['f']),
    object({'f': now}, ['f']),
  ))
    line.replaceFirst('field "f" ', ''),
];

void main() {
  test('the same document has no finding', () {
    final document = api(
      {
        '/users/{id}': {
          'get': op(
            ok: ref('User'),
            parameters: [
              {'name': 'id', 'in': 'path', 'required': true, 'schema': integer},
            ],
          ),
          'put': op(body: object({'name': string}, ['name'])),
        },
      },
      schemas: {
        'User': object({'id': integer, 'boss': ref('User')}, ['id']),
      },
    );
    expect(diff(document, document), isEmpty);
  });

  group('operations', () {
    test('a route or a method removed, with the action when known', () {
      expect(
        diff(
          api({
            '/users': {
              'get': op(),
              'post': op(body: object({'a': string})),
            },
            '/users/{id}': {'get': op(action: 'UserController@show')},
          }),
          api({
            '/users': {'get': op()},
          }),
        ),
        [
          'BREAKING POST /users: method removed',
          'BREAKING GET /users/{id} (UserController@show): route removed',
        ],
      );
    });

    test('a route added is fine; a path parameter renamed too', () {
      Json param(String name, Json schema) => {
        'name': name,
        'in': 'path',
        'required': true,
        'schema': schema,
      };
      Json users(String name, Json schema) => {
        '/users/{$name}': {
          'get': op(parameters: [param(name, schema)]),
        },
      };
      expect(
        diff(
          api(users('user', integer)),
          api({
            ...users('id', integer),
            '/posts': {'get': op()},
          }),
        ),
        isEmpty,
      );
      expect(diff(api(users('user', string)), api(users('id', integer))), [
        'BREAKING GET /users/{user}: path parameter "user": type changed from '
            'string to integer',
      ]);
    });

    test('parameters: new and required, now required, removed', () {
      Json query(String name, {bool required = false, String at = 'query'}) => {
        'name': name,
        'in': at,
        'required': required,
        'schema': string,
      };
      Json get(List<Json> parameters) => api({
        '/x': {'get': op(parameters: parameters)},
      });
      expect(
        diff(
          get([query('q'), query('sort'), query('X-Tenant', at: 'header')]),
          get([
            query('q', required: true),
            query('page'),
            query('year', required: true),
            query('X-App', required: true, at: 'header'),
            // A header's name has no case.
            query('x-tenant', at: 'header'),
          ]),
        ),
        [
          'BREAKING GET /x: query parameter "q": now required',
          'BREAKING GET /x: query parameter "year": new and required',
          'BREAKING GET /x: header parameter "X-App": new and required',
          'WARNING GET /x: query parameter "sort": removed, so what old '
              'clients send is ignored',
        ],
      );
    });

    test('authentication newly required, or another one', () {
      final bearer = {
        'bearerAuth': {'type': 'http', 'scheme': 'bearer'},
      };
      final basic = {
        'bearerAuth': {'type': 'http', 'scheme': 'basic'},
      };
      const token = [
        {'bearerAuth': <String>[]},
      ];
      Json secured(Object? security, Json schemes) => api({
        '/x': {'get': op(security: security)},
      }, schemes: schemes);
      expect(diff(secured(null, {}), secured(token, bearer)), [
        'BREAKING GET /x: authentication newly required',
      ]);
      expect(diff(secured(token, bearer), secured(token, basic)), [
        'BREAKING GET /x: authentication changed',
      ]);
      expect(diff(secured(token, bearer), secured(null, {})), isEmpty);
      // A scope an old token may not have; one no longer asked for.
      Json scoped(List<String> scopes) => secured([
        {'bearerAuth': scopes},
      ], bearer);
      expect(diff(scoped(['read']), scoped(['read', 'write'])), [
        'BREAKING GET /x: authentication changed',
      ]);
      expect(diff(scoped(['read', 'write']), scoped(['read'])), isEmpty);
      // `{}` in the list: a token is accepted, not needed.
      expect(
        diff(
          secured(null, {}),
          secured([...token, <String, Object?>{}], bearer),
        ),
        isEmpty,
      );
    });
  });

  group('requests', () {
    test('a new required field, a field now required, one removed', () {
      expect(
        body(
          object({'a': string, 'b': string}),
          object({'a': string, 'c': string, 'd': string}, ['a', 'c']),
        ),
        [
          'BREAKING field "a" now required',
          'BREAKING field "c" new and required',
          'WARNING field "b" removed, so what old clients send is ignored',
        ],
      );
      expect(
        body(object({'a': string}), {
          ...object({}),
          'additionalProperties': false,
        }),
        ['BREAKING field "a" no longer accepted'],
      );
    });

    test('types and formats', () {
      expect(input(string, integer), [
        'BREAKING type changed from string to integer',
      ]);
      expect(input(integer, {'type': 'number'}), isEmpty);
      expect(input({'type': 'number'}, integer), [
        'BREAKING type changed from number to integer',
      ]);
      expect(
        input({
          'type': ['string', 'null'],
        }, string),
        ['BREAKING no longer nullable'],
      );
      expect(input({'nullable': true}, {'nullable': true}), isEmpty);
      expect(input(string, {'type': 'string', 'format': 'email'}), [
        'BREAKING format email added',
      ]);
      expect(input({'type': 'string', 'format': 'email'}, string), isEmpty);
      // `password` only says how to show the field.
      expect(input(string, {'type': 'string', 'format': 'password'}), isEmpty);
      // No type rule before: what clients send is not known, and the bound
      // is not new (a bound is only documented with a type).
      expect(input({}, {'type': 'string', 'maxLength': 5}), [
        'UNKNOWN type is now string, the old document gave none',
      ]);
    });

    test('enums, bounds and patterns', () {
      expect(
        input(
          {
            'enum': ['a', 'b'],
          },
          {
            'type': 'string',
            'enum': ['b', 'c'],
          },
        ),
        ['BREAKING no longer accepts "a"'],
      );
      expect(
        input(string, {
          'type': 'string',
          'enum': ['a', 'b'],
        }),
        ['BREAKING accepts only "a", "b" now'],
      );
      expect(
        input(
          {'type': 'string', 'minLength': 2, 'maxLength': 100},
          {'type': 'string', 'minLength': 3, 'maxLength': 50},
        ),
        [
          'BREAKING minLength is now 3 (was 2)',
          'BREAKING maxLength is now 50 (was 100)',
        ],
      );
      expect(
        input(
          {'type': 'integer', 'minimum': 2, 'maximum': 5},
          {'type': 'integer', 'minimum': 1, 'maximum': 6},
        ),
        isEmpty,
      );
      expect(input(integer, {'type': 'integer', 'maximum': 9}), [
        'BREAKING maximum is now 9 (was none)',
      ]);
      expect(input(string, {'type': 'string', 'minLength': 0}), isEmpty);
      expect(input(string, {'type': 'string', 'pattern': 'a'}), [
        'BREAKING pattern a added',
      ]);
      expect(
        input(
          {'type': 'string', 'pattern': 'a'},
          {'type': 'string', 'pattern': 'b'},
        ),
        ['UNKNOWN pattern changed from a to b'],
      );
    });

    test('nested objects and array items', () {
      expect(
        body(
          object({
            'address': object({'city': string}),
            'tags': {'type': 'array', 'items': string},
          }),
          object({
            'address': object({'city': string, 'zip': string}, ['zip']),
            'tags': {'type': 'array', 'items': integer},
          }),
        ),
        [
          'BREAKING field "address.zip" new and required',
          'BREAKING field "tags.*" type changed from string to integer',
        ],
      );
    });

    test('a file rule makes the body multipart: JSON is still read', () {
      Json upload(String type, Json schema) => api({
        '/x': {
          'post': {
            ...op(),
            'requestBody': {
              'content': {
                type: {'schema': schema},
              },
            },
          },
        },
      });
      const file = {'type': 'string', 'format': 'binary'};
      final name = object({'name': string});
      expect(
        diff(
          upload('application/json', name),
          upload('multipart/form-data', object({'name': string, 'f': file})),
        ),
        isEmpty,
      );
      expect(diff(upload('text/csv', name), upload('application/json', name)), [
        'BREAKING POST /x: request body: text/csv no longer accepted',
      ]);
      // The size limit of a file is only in its description.
      Json limited(int kb) => {
        ...file,
        'description': 'File size: at most $kb KB.',
      };
      expect(input(limited(20), limited(10)), [
        'UNKNOWN description changed from "File size: at most 20 KB." to '
            '"File size: at most 10 KB."',
      ]);
    });

    test('a body where there was none', () {
      List<String> added({required bool required}) => diff(
        api({
          '/x': {'post': op()},
        }),
        api({
          '/x': {
            'post': {
              ...op(),
              'requestBody': {
                'required': required,
                'content': {
                  'application/json': {
                    'schema': object({'a': string}, ['a']),
                  },
                },
              },
            },
          },
        }),
      );
      expect(added(required: false), isEmpty);
      expect(added(required: true), [
        'BREAKING POST /x: request body: field "a" new and required',
      ]);
    });

    test('a body without documented fields is not judged', () {
      const open = {'type': 'object'};
      expect(body(open, open), isEmpty);
      final document = api({
        '/x': {'post': op(body: open)},
      });
      expect(unseen(document, document), ['POST /x: request body']);
      expect(body(object({'a': string}), open), [
        'UNKNOWN fields no longer documented',
      ]);
      expect(body(open, object({'a': string}, ['a'])), [
        'BREAKING field "a" new and required',
      ]);
      expect(body(open, object({'a': string})), [
        'UNKNOWN rules newly declared, the old ones are not known',
      ]);
    });
  });

  group('responses', () {
    test('fields removed, no longer required, nullable, retyped', () {
      expect(
        output(
          object(
            {'id': integer, 'email': string, 'nick': string, 'name': string},
            ['id', 'email', 'name'],
          ),
          object(
            {
              'id': string,
              'name': {
                'type': ['string', 'null'],
              },
              'nick': string,
              'extra': string,
            },
            ['id'],
          ),
        ),
        [
          'BREAKING field "id" type changed from integer to string',
          'BREAKING field "email" removed',
          'BREAKING field "name" now nullable',
          'BREAKING field "name" no longer required',
        ],
      );
      // Read as null, silently (the total of a paginator).
      expect(output(object({'a': string}), object({})), [
        'BREAKING field "a" removed',
      ]);
    });

    test('types: what the client reads strictly', () {
      expect(field(integer, {'type': 'number'}), [
        'BREAKING type changed from integer to number',
      ]);
      expect(field({'type': 'number'}, integer), isEmpty);
      expect(field({'type': 'string', 'format': 'date-time'}, string), [
        'BREAKING format changed from date-time to none',
      ]);
      expect(
        field(
          {'type': 'string', 'format': 'date-time'},
          {'type': 'string', 'format': 'date'},
        ),
        ['WARNING format changed from date-time to date'],
      );
      expect(field({'type': 'string', 'format': 'uuid'}, string), [
        'WARNING format changed from uuid to none',
      ]);
      expect(field(string, {'type': 'string', 'format': 'uuid'}), isEmpty);
      expect(field({}, string), isEmpty);
      expect(field(string, {}), ['UNKNOWN type no longer documented']);
      expect(field(string, {'type': 'string', 'maxLength': 5}), isEmpty);
    });

    test('a new enum value is a warning', () {
      expect(
        field(
          {
            'enum': ['a', 'b'],
          },
          {
            'enum': ['a', 'c'],
          },
        ),
        ['WARNING new value "c"'],
      );
      expect(
        field({
          'enum': ['a'],
        }, string),
        ['WARNING no longer limited to "a"'],
      );
    });

    test('statuses', () {
      List<String> statuses(Json old, Json now) => [
        for (final line in diff(
          api({
            '/x': {'get': op(responses: old)},
          }),
          api({
            '/x': {'get': op(responses: now)},
          }),
        ))
          line.replaceFirst('GET /x: ', ''),
      ];
      final ok = answer(string);
      const empty = {'description': 'ok'};
      // The generated client accepts any 2xx.
      expect(statuses({'200': ok}, {'201': ok}), [
        'WARNING response 200: status is now 201, with a body old clients read',
      ]);
      expect(statuses({'200': ok}, {'201': answer(integer)}), [
        'BREAKING response 200: removed, and 201 has another body',
        'BREAKING response 200: type changed from string to integer',
      ]);
      expect(statuses({'200': ok}, {'204': empty}), [
        'BREAKING response 200: removed, and 204 has another body',
        'BREAKING response 200: body removed',
      ]);
      expect(statuses({'204': empty}, {'302': empty}), [
        'BREAKING response 204: status is now 302',
      ]);
      // Both new ones are named.
      expect(statuses({'200': ok}, {'201': ok, '202': ok}), [
        'WARNING response 200: status is now 201, with a body old clients read',
        'UNKNOWN response 202: new next to the one old clients know',
      ]);
      // A second one: which of the two answers is not in the document.
      expect(statuses({'200': ok}, {'200': ok, '202': ok}), [
        'UNKNOWN response 202: new next to the one old clients know',
      ]);
      expect(statuses({'200': ok, '202': ok}, {'200': ok}), [
        'BREAKING response 202: removed',
      ]);
      expect(statuses({'200': ok, '404': ok}, {'200': ok, '403': ok}), [
        'WARNING response 404: removed',
        'WARNING response 403: new, so a request that worked can be refused',
      ]);
      // Not declared with .returns(): the status is a default.
      expect(statuses({'201': empty}, {'200': ok}), [
        'UNKNOWN response 201: status is now 200, and the old one was not '
            'declared',
      ]);
      expect(statuses({'200': empty}, {'200': ok}), [
        'UNKNOWN response 200: body newly declared, so it cannot be compared',
      ]);
      expect(statuses({'200': empty}, {'200': empty}), isEmpty);
      final document = api({
        '/x': {
          'get': op(responses: {'200': empty}),
          'delete': op(responses: {'204': empty}),
        },
      });
      expect(unseen(document, document), ['GET /x: response 200']);
      expect(statuses({'200': ok}, {'200': empty}), [
        'UNKNOWN response 200: body no longer declared, so it cannot be '
            'compared',
      ]);
      expect(statuses({'200': ok}, {'200': answer(string, type: 'text/csv')}), [
        'BREAKING response 200: application/json is now text/csv',
      ]);
      // The client reads any JSON: a route may only now say which it is.
      const jsonApi = 'application/vnd.api+json';
      expect(statuses({'200': ok}, {'200': answer(string, type: jsonApi)}), [
        'WARNING response 200: application/json is now $jsonApi',
      ]);
      expect(statuses({'200': answer(string, type: jsonApi)}, {'200': ok}), [
        'WARNING response 200: $jsonApi is now application/json',
      ]);
      expect(statuses({'200': ok}, {'200': answer(integer, type: jsonApi)}), [
        'BREAKING response 200: type changed from string to integer',
        'WARNING response 200: application/json is now $jsonApi',
      ]);
    });
  });

  group('references and combinations', () {
    test('a map: the values of additionalProperties', () {
      Json map(Object? values) => {
        'type': 'object',
        'additionalProperties': values,
      };
      expect(output(map(string), map(integer)), [
        'BREAKING field "*" type changed from string to integer',
      ]);
      expect(output(map(string), map(string)), isEmpty);
      expect(input(map(string), map(integer)), [
        'BREAKING field "f.*" type changed from string to integer',
      ]);
      expect(input(map(string), map({'type': 'string', 'maxLength': 5})), [
        'BREAKING field "f.*" maxLength is now 5 (was none)',
      ]);
      // A documented field becomes one of the map's.
      expect(body(object({'a': string}), map(integer)), [
        'BREAKING field "a" type changed from string to integer',
      ]);
      expect(output(map(string), map(true)), [
        'UNKNOWN other fields than the documented ones changed',
      ]);
    });

    test('deeper than 200 levels: unknown, unless nothing changed', () {
      Json nested(Json inside) {
        var schema = inside;
        for (var i = 0; i < 250; i++) {
          schema = object({'a': schema});
        }
        return schema;
      }

      expect(output(nested(string), nested(string)), isEmpty);
      final found = output(nested(string), nested(integer));
      expect(found, hasLength(1));
      expect(found.single, startsWith('UNKNOWN field "a.a.'));
      expect(found.single, endsWith('nested too deep'));

      // Through references: the words are the same, the end is not.
      Json chain(Json end) => {
        for (var i = 0; i < 250; i++) 'S$i': object({'a': ref('S${i + 1}')}),
        'S250': end,
      };
      expect(output(ref('S0'), ref('S0'), was: chain(string)), isEmpty);
      expect(
        output(ref('S0'), ref('S0'), was: chain(string), then: chain(integer)),
        [endsWith('nested too deep')],
      );
    });

    test('an oneOf that meets itself: judged once, in each place', () {
      Json document(Json leaf) => api(
        {
          '/a': {'get': op(ok: ref('Tree'))},
          '/b': {'get': op(ok: ref('Tree'))},
        },
        schemas: {
          'Tree': object(
            {
              'child': {
                'oneOf': [ref('Tree'), leaf],
              },
            },
            ['child'],
          ),
        },
      );
      final found = diff(document(string), document(integer));
      expect(found, hasLength(2));
      expect(found.first, startsWith('BREAKING GET /a: response 200: field'));
      expect(found.last, startsWith('BREAKING GET /b: response 200: field'));
      expect(diff(document(string), document(string)), isEmpty);
    });

    test('an unchanged document has no finding, whatever is in it', () {
      final odd = api(
        {
          '/x': {
            'post': op(
              body: {
                'oneOf': [ref('Node'), ref('Gone'), string],
              },
              ok: object(
                {
                  'elsewhere': {r'$ref': 'other.json#/User'},
                  'loop': ref('Loop'),
                  'not': {'type': 'string', 'not': ref('Node')},
                  'if': {'if': ref('Node'), 'then': ref('Loop')},
                  'any': true,
                  'none': false,
                  'map': {
                    'type': 'object',
                    'additionalProperties': ref('Node'),
                  },
                },
                ['elsewhere', 'undocumented'],
              ),
            ),
          },
        },
        schemas: {
          'Loop': ref('Loop'),
          'Node': object({
            'next': {
              'anyOf': [
                ref('Node'),
                {'type': 'null'},
              ],
            },
            'either': {
              'oneOf': [ref('Node'), integer],
            },
          }),
        },
      );
      expect(diff(odd, odd), isEmpty);
    });

    test(r'$ref: each operation that uses the schema is named', () {
      Json document(Json user) => api(
        {
          '/a': {'get': op(ok: ref('User'))},
          '/b': {
            'get': op(
              ok: object({
                'data': {'type': 'array', 'items': ref('User')},
              }),
            ),
          },
        },
        schemas: {'User': user},
      );
      expect(diff(document(object({'email': string})), document(object({}))), [
        'BREAKING GET /a: response 200: field "email" removed',
        'BREAKING GET /b: response 200: field "data.*.email" removed',
      ]);
    });

    test('a recursive schema ends, and is compared in every operation', () {
      Json document(Json extra) => api(
        {
          '/posts': {'get': op(ok: ref('Post'))},
          '/users': {'get': op(ok: ref('User'))},
        },
        schemas: {
          'User': object({
            'posts': {'type': 'array', 'items': ref('Post')},
            ...extra,
          }),
          'Post': object({'author': ref('User')}),
        },
      );
      expect(diff(document({'email': string}), document({})), [
        'BREAKING GET /posts: response 200: field "author.email" removed',
        'BREAKING GET /users: response 200: field "email" removed',
      ]);
    });

    test('allOf is one schema; a wrapper of one alternative too', () {
      final base = {
        'Base': object({'id': integer}, ['id']),
      };
      final whole = object({'id': integer, 'name': string}, ['id', 'name']);
      final parts = {
        'allOf': [
          ref('Base'),
          object({'name': string}, ['name']),
        ],
      };
      expect(output(whole, parts, was: base), isEmpty);
      expect(output(parts, whole, was: base), isEmpty);
      expect(output(parts, ref('Base'), was: base), [
        'BREAKING field "name" removed',
      ]);
      Json orNull(Object? schema) => {
        'oneOf': [
          schema,
          {'type': 'null'},
        ],
      };
      expect(field(whole, orNull(whole)), ['BREAKING now nullable']);
      expect(field(orNull(whole), whole), isEmpty);
    });

    test('oneOf: each alternative needs a match', () {
      final card = object({'number': string}, ['number']);
      final bank = object({'iban': string}, ['iban']);
      Json one(List<Json> of) => {'oneOf': of};
      expect(body(one([card, bank]), one([bank, card])), isEmpty);
      expect(body(card, one([card, bank])), isEmpty);
      expect(body(one([card, bank]), one([card])), [
        'BREAKING alternative 2 of the old document has no match (closest: '
            'field "number" new and required)',
      ]);
      expect(output(one([card, bank]), one([card])), isEmpty);
      expect(output(one([card]), one([card, bank])), [
        'BREAKING alternative 2 is not known to old clients (closest: field '
            '"number" removed)',
      ]);
    });

    test('what cannot be judged is unknown, never fine', () {
      expect(output(ref('Gone'), string), [
        'UNKNOWN #/components/schemas/Gone cannot be followed',
      ]);
      expect(output(ref('Loop'), string, was: {'Loop': ref('Loop')}), [
        'UNKNOWN #/components/schemas/Loop cannot be followed',
      ]);
      expect(
        input(
          {'type': 'string', 'not': string},
          {'type': 'string', 'not': integer},
        ),
        ['UNKNOWN "not" changed, which is not judged'],
      );
      // The same words, but what they refer to may differ.
      expect(
        output(
          {'type': 'string', 'not': ref('A')},
          {'type': 'string', 'not': ref('A')},
          was: {'A': string},
          then: {'A': integer},
        ),
        ['UNKNOWN "not" changed, which is not judged'],
      );
    });

    test('documentation is not a change', () {
      expect(
        output(
          {'type': 'string', 'description': 'a', 'example': 1},
          {'type': 'string', 'title': 'b', 'x-note': 1},
        ),
        isEmpty,
      );
    });
  });
}
