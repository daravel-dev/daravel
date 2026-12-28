import 'radix_tree.dart';
import '../http/resources.dart';
import '../support/idempotent_middleware.dart';
import '../validation/schema.dart';
import 'route_entry.dart';

/// Builds an OpenAPI 3.1 document from the compiled route table
/// (`dartisan openapi:generate`, the live `/docs/api` page).
///
/// Paths, methods, operation ids (route names), path parameters with their
/// constraints, tags and summaries come from the routes. Input schemas come
/// from `.validates(FormRequest)` / `.rules({...})` (request bodies for
/// writes, query parameters for reads) and responses from `.returns(...)`,
/// wrapped in Laravel's resource and paginator envelopes. Middleware drives
/// the documented error responses: `auth` adds bearer security and 401,
/// `can:` adds 403, `throttle` adds 429, validation adds 422, and
/// `.idempotent()` the `Idempotency-Key` header with 400, 409, 422 and 503.
/// They are read
/// from the middleware that run on a compiled route
/// ([RouteEntry.runningMiddlewareEntries]: middleware groups written out,
/// also a group inside a group), so an `auth` that a group brings in
/// documents the route as one that needs a token, whether the route keeps
/// the whole group or not; no middleware factory is called.
///
/// The middleware are recognised by their alias as written: `auth` or
/// `auth:<guard>`, `can:<ability>`, and an alias that starts with
/// `throttle`. A middleware instance (an `AuthenticateMiddleware` passed as
/// itself), an alias registered under another name and a closure are not
/// recognised and add nothing to the operation.
Map<String, Object?> buildOpenApi(
  Iterable<RouteEntry> routes, {
  String title = 'Daravel API',
  String version = '1.0.0',
  String? serverUrl,
}) {
  final paths = <String, Map<String, Object?>>{};
  final schemas = <String, Object?>{};
  // What a `$ref` names, also when a later route registers it.
  final named = {
    for (final route in routes)
      if (route.declaredResponse case RouteResponse(
        :final name?,
        :final schema,
      ))
        name: schema,
  };
  var usesAuth = false;
  var usesKeys = false;
  for (final route in routes) {
    // The framework's own pages (the live `/docs/api` reference).
    // WebSocket endpoints are not HTTP operations OpenAPI can describe.
    if ((route.routeName ?? '').startsWith('daravel.') || route.isWebSocket) {
      continue;
    }
    // `{post:slug?}` is `{post}`: OpenAPI has no optional or typed segments.
    final path = route.path
        .replaceAll('?}', '}')
        .replaceAllMapped(
          RegExp(r'\{([^{}:]+):[^{}]+\}'),
          (match) => '{${match[1]}}',
        );
    // The aliases that run, those of a middleware group one by one.
    final aliases = route.runningMiddlewareEntries.whereType<String>().toList();
    final authenticated = aliases.any(
      (m) => m == 'auth' || m.startsWith('auth:'),
    );
    usesAuth = usesAuth || authenticated;
    usesKeys = usesKeys || route.idempotency != null;
    final rules = route.documentedRules();
    final input = rules == null ? null : rulesToJsonSchema(rules);
    for (final method in route.methods) {
      if (method == 'HEAD' || method == 'OPTIONS') {
        continue;
      }
      final lower = method.toLowerCase();
      final write = const {'post', 'put', 'patch'}.contains(lower);
      final validates = write || input != null;
      // What the middleware passes by, a read, has no key.
      final key = lower == 'get' ? null : route.idempotency;
      final declared = route.declaredResponse;
      final status =
          declared?.status ??
          (lower == 'post' ? 201 : (lower == 'delete' ? 204 : 200));
      final queryProperties = !write && input != null
          ? (input['properties'] as Map<String, Object?>? ?? const {})
          : const <String, Object?>{};
      final queryRequired = !write && input != null
          ? ((input['required'] as List<Object?>?) ?? const [])
          : const <Object?>[];
      final operation = <String, Object?>{
        'operationId': route.routeName ?? _operationId(lower, path),
        if (route.summaryText != null) 'summary': route.summaryText,
        'tags': route.tagList.isNotEmpty ? route.tagList : [_tag(path)],
        if (route.actionName != null) 'x-daravel-action': route.actionName,
        if (route.parameterNames.isNotEmpty ||
            queryProperties.isNotEmpty ||
            key != null)
          'parameters': [
            for (final name in route.parameterNames)
              <String, Object?>{
                'name': name,
                'in': 'path',
                'required': !RadixTree.splitPath(route.path).any(
                  (s) =>
                      RadixTree.isOptional(s) && RadixTree.paramName(s) == name,
                ),
                'schema': _schema(route.constraints[name]),
              },
            for (final MapEntry(key: name, value: schema)
                in queryProperties.entries)
              <String, Object?>{
                'name': name,
                'in': 'query',
                'required': queryRequired.contains(name),
                'schema': schema,
              },
            if (key != null)
              <String, Object?>{
                'name': IdempotentMiddleware.header,
                'in': 'header',
                'required': key.required,
                'description':
                    'A random key per request, the same in its retries: a '
                    'repeat gets the first answer and does not run again.',
                'schema': {'type': 'string', 'minLength': 1, 'maxLength': 257},
              },
          ],
        if (write)
          'requestBody': <String, Object?>{
            'required': true,
            'content': {
              // File rules (format: binary) need a multipart body.
              (input != null && _hasBinary(input)
                  ? 'multipart/form-data'
                  : 'application/json'): {
                'schema': input ?? {'type': 'object'},
              },
            },
          },
        if (authenticated)
          'security': [
            {'bearerAuth': <String>[]},
          ],
        'responses': <String, Object?>{
          '$status': {
            'description': 'Successful response',
            if (declared != null && declared.isFile && status != 204) ...{
              'headers': {
                'Content-Disposition': {
                  'description': 'The file name (`attachment; filename=...`).',
                  'schema': {'type': 'string'},
                },
              },
              'content': {
                declared.contentType ?? 'application/octet-stream': {
                  'schema': RouteResponse.binarySchema,
                },
              },
            } else if (declared != null && status != 204)
              'content': {
                declared.contentType ?? 'application/json': {
                  'schema': _envelope(declared, schemas, named),
                },
              },
          },
          if (key != null)
            '400': {r'$ref': '#/components/responses/IdempotencyKeyInvalid'},
          if (authenticated)
            '401': {r'$ref': '#/components/responses/Unauthenticated'},
          if (aliases.any((m) => m.startsWith('can:')) ||
              route.formRequest != null)
            '403': {r'$ref': '#/components/responses/Forbidden'},
          if (route.parameterNames.isNotEmpty)
            '404': {r'$ref': '#/components/responses/NotFound'},
          if (key != null)
            '409': {r'$ref': '#/components/responses/IdempotencyConflict'},
          if (validates || key != null)
            '422': {r'$ref': '#/components/responses/ValidationError'},
          if (aliases.any((m) => m.startsWith('throttle')))
            '429': {r'$ref': '#/components/responses/TooManyRequests'},
          if (key != null)
            '503': {r'$ref': '#/components/responses/IdempotencyUnavailable'},
        },
      };
      (paths[path] ??= <String, Object?>{})[lower] = operation;
    }
  }
  final message = {
    'type': 'object',
    'properties': {
      'message': {'type': 'string'},
    },
  };
  Map<String, Object?> response(String description, [Object? schema]) => {
    'description': description,
    'content': {
      'application/json': {'schema': schema ?? message},
    },
  };
  return <String, Object?>{
    'openapi': '3.1.0',
    'info': {'title': title, 'version': version},
    if (serverUrl != null)
      'servers': [
        {'url': serverUrl},
      ],
    'paths': Map<String, Object?>.fromEntries(
      paths.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    ),
    'components': {
      if (schemas.isNotEmpty)
        'schemas': Map<String, Object?>.fromEntries(
          schemas.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
        ),
      if (usesAuth)
        'securitySchemes': {
          'bearerAuth': {'type': 'http', 'scheme': 'bearer'},
        },
      'responses': {
        'Unauthenticated': response('Unauthenticated.'),
        'Forbidden': response('This action is unauthorized.'),
        'NotFound': response('Not Found'),
        'TooManyRequests': response('Too Many Attempts.'),
        if (usesKeys) ...{
          'IdempotencyKeyInvalid': response(
            'The Idempotency-Key header is missing or malformed.',
          ),
          'IdempotencyConflict': response(
            'A request with this Idempotency-Key is still running (come back '
            'after Retry-After), or its answer was not stored.',
          ),
          'IdempotencyUnavailable': response(
            'The request was refused before it ran; send it again. With the '
            'header Idempotency-Replayed it ran and failed before: this key '
            'gets no other answer.',
          ),
        },
        'ValidationError': response('The given data was invalid.', {
          'type': 'object',
          'required': ['message', 'errors'],
          'properties': {
            'message': {'type': 'string'},
            'errors': {
              'type': 'object',
              'additionalProperties': {
                'type': 'array',
                'items': {'type': 'string'},
              },
            },
          },
        }),
      },
    },
  };
}

/// The response schema of [response] in Laravel's envelope, its rows under
/// [ResourceWrapping.key]; named item schemas are registered in [schemas]
/// and referenced. [named] holds those of all routes.
Map<String, Object?> _envelope(
  RouteResponse response,
  Map<String, Object?> schemas,
  Map<String, Map<String, Object?>> named,
) {
  final name = response.name;
  final Map<String, Object?> item;
  if (name == null) {
    item = response.schema;
  } else {
    schemas[name] = response.schema;
    item = {r'$ref': '#/components/schemas/$name'};
  }
  const nullableString = {
    'type': ['string', 'null'],
  };
  const nullableInt = {
    'type': ['integer', 'null'],
  };
  // A JSON:API document has `data`, whatever the wrapper is.
  final type = response.contentType ?? '';
  final key = type.startsWith('application/vnd.api+json')
      ? 'data'
      : ResourceWrapping.key;
  Map<String, Object?> wrapped(Map<String, Object?> data) =>
      key == null || response.raw
      ? data
      : {
          'type': 'object',
          'required': [key],
          'properties': {key: data},
        };
  // Without a wrapper the rows of a page are under `data`.
  final rows = key ?? 'data';
  Map<String, Object?> ofResource(Map<String, Object?> meta) => {
    'type': 'object',
    'required': [rows, 'links', 'meta'],
    'properties': {
      rows: {'type': 'array', 'items': item},
      'links': {
        'type': 'object',
        'properties': {
          'first': nullableString,
          'last': nullableString,
          'prev': nullableString,
          'next': nullableString,
        },
      },
      'meta': {'type': 'object', 'properties': meta},
    },
  };
  // The paginator itself has all of it beside its rows.
  Map<String, Object?> asItIs(Map<String, Object?> meta) => {
    'type': 'object',
    'required': ['data'],
    'properties': {
      'data': {'type': 'array', 'items': item},
      ...meta,
      if (meta.containsKey('current_page')) 'first_page_url': nullableString,
      if (meta.containsKey('last_page')) 'last_page_url': nullableString,
      'next_page_url': nullableString,
      'prev_page_url': nullableString,
    },
  };
  final page = response.raw ? asItIs : ofResource;
  return switch (response.shape) {
    ResponseShape.raw => item,
    // A resource that has a member of this name itself gets no wrapper.
    ResponseShape.item when _hasMember(response.schema, key, named) => item,
    ResponseShape.item => wrapped(item),
    ResponseShape.collection => wrapped({'type': 'array', 'items': item}),
    // PaginatedResourceResponse: the paginator array minus data and URLs.
    ResponseShape.paginated => page({
      'current_page': {'type': 'integer'},
      'from': nullableInt,
      'last_page': {'type': 'integer'},
      'links': {
        'type': 'array',
        'items': {
          'type': 'object',
          'properties': {
            'url': nullableString,
            'label': {'type': 'string'},
            'page': nullableInt,
            'active': {'type': 'boolean'},
          },
        },
      },
      'path': {'type': 'string'},
      'per_page': {'type': 'integer'},
      'to': nullableInt,
      'total': {'type': 'integer'},
    }),
    ResponseShape.simplePaginated => page({
      'current_page': {'type': 'integer'},
      'current_page_url': {'type': 'string'},
      'from': nullableInt,
      'path': {'type': 'string'},
      'per_page': {'type': 'integer'},
      'to': nullableInt,
    }),
    ResponseShape.cursorPaginated => page({
      'path': {'type': 'string'},
      'per_page': {'type': 'integer'},
      'next_cursor': nullableString,
      'prev_cursor': nullableString,
    }),
  };
}

/// Whether [schema] has a member [key], behind a `$ref` to one of [named] and
/// behind `oneOf: [it, {type: null}]`.
bool _hasMember(
  Map<String, Object?> schema,
  String? key,
  Map<String, Map<String, Object?>> named,
) {
  final seen = <Object>{};
  while (seen.add(schema)) {
    schema = switch (schema[r'$ref'] ?? schema['oneOf'] ?? schema['anyOf']) {
      final String ref => named[ref.split('/').last] ?? schema,
      [final Map<String, Object?> item, {'type': 'null'}] ||
      [{'type': 'null'}, final Map<String, Object?> item] => item,
      _ => schema,
    };
  }
  final members = schema['properties'];
  return members is Map && members.containsKey(key);
}

Map<String, Object?> _schema(RegExp? constraint) {
  if (constraint == null) {
    return {'type': 'string'};
  }
  if (constraint.pattern == RoutePatterns.number.pattern) {
    return {'type': 'integer'};
  }
  if (constraint.pattern == RoutePatterns.uuid.pattern) {
    return {'type': 'string', 'format': 'uuid'};
  }
  return {'type': 'string', 'pattern': constraint.pattern};
}

String _tag(String path) {
  final segments = path
      .split('/')
      .where((s) => s.isNotEmpty && !s.startsWith('{'))
      .toList();
  if (segments.isEmpty) {
    return 'default';
  }
  return segments.first == 'api' && segments.length > 1
      ? segments[1]
      : segments.first;
}

String _operationId(String method, String path) {
  final words = path
      .split(RegExp(r'[/{}?-]+'))
      .where((s) => s.isNotEmpty)
      .map((s) => s[0].toUpperCase() + s.substring(1));
  return words.isEmpty ? '${method}Root' : '$method${words.join()}';
}

/// Whether [schema] has a `format: binary` property at any depth.
bool _hasBinary(Object? schema) => switch (schema) {
  Map<Object?, Object?>() =>
    schema['format'] == 'binary' || schema.values.any(_hasBinary),
  List<Object?>() => schema.any(_hasBinary),
  _ => false,
};
