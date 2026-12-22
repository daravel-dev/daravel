import 'dart:convert';

/// What a change does to a client built for the old document, worst first.
enum ApiRisk {
  /// The old client fails, or loses something it reads.
  breaking,

  /// The old client runs; the application around it may not expect this.
  warning,

  /// The two documents do not say enough to tell.
  unknown,
}

/// One difference between two versions of an API.
final class ApiFinding {
  /// A finding on [method] and [path] (the old document's).
  ApiFinding(this.risk, this.method, this.path, this.action, this.message);

  /// What it does to an old client.
  final ApiRisk risk;

  /// `GET`.
  final String method;

  /// `/users/{id}`.
  final String path;

  /// `UserController@show` (`x-daravel-action`), when known.
  final String? action;

  /// `response 200: field "email" removed`.
  final String message;

  /// Names the finding in an `--allow` file: without the risk and the
  /// action, so a renamed controller does not bring it back.
  String get key => '$method $path: $message';

  @override
  String toString() =>
      '${risk.name.toUpperCase()} $method $path'
      '${action == null ? '' : ' ($action)'}: $message';
}

/// What breaks a client built for the OpenAPI document [old] when the
/// server answers as [now] says, worst first.
///
/// The measure is the client `client:flutter` generates: it sends what the
/// old rules allowed, and its models cast each field to the old type, throw
/// on a `null` or a missing field the old schema promised, parse dates, and
/// read a missing optional field as null (a paginator's `total` too). So a
/// request may only become wider and a response only narrower.
List<ApiFinding> compareApis(
  Map<String, Object?> old,
  Map<String, Object?> now,
) {
  final findings = _Comparison(_Document(old), _Document(now)).run();
  return [
    for (final risk in ApiRisk.values) ...findings.where((f) => f.risk == risk),
  ];
}

typedef _Json = Map<String, Object?>;

_Json _map(Object? value) => value is _Json ? value : const {};
List<Object?> _list(Object? value) => value is List<Object?> ? value : const [];

/// Lower and upper bounds; the lengths count from 0 when absent.
const _lower = ['minLength', 'minItems', 'minProperties', 'minimum'];
const _upper = ['maxLength', 'maxItems', 'maxProperties', 'maximum'];

/// Keywords the comparison reads, or that only document. A change of any
/// other one is reported as unknown.
const Set<String> _known = {
  ..._lower, ..._upper, //
  'type', 'nullable', 'format', 'enum', 'pattern', 'properties', 'required',
  'items', 'additionalProperties', 'alternatives', 'description', 'title',
  'summary', 'example', 'examples', 'deprecated', r'$comment', 'externalDocs',
};

/// An OpenAPI document whose references are followed.
final class _Document {
  _Document(this.root);

  final _Json root;
  final Map<Object, _Json> _flat = Map.identity();

  /// What [ref] names, or null when it is not in this document.
  Object? _follow(String ref) {
    if (!ref.startsWith('#/')) {
      return null;
    }
    Object? node = root;
    for (final part in ref.substring(2).split('/')) {
      final key = Uri.decodeComponent(part)
          .replaceAll('~1', '/')
          .replaceAll('~0', '~');
      node = _map(node)[key];
    }
    return node;
  }

  /// A parameter, body or response, which may be a reference.
  _Json object(Object? node) {
    for (var hops = 0; hops < 10; hops++) {
      final ref = _map(node)[r'$ref'];
      if (ref is! String) {
        break;
      }
      node = _follow(ref);
    }
    return _map(node);
  }

  /// [schema] with its references, `allOf` and "X or null" written out.
  /// `type` is a set without `null`, which `nullable` holds; the choices of
  /// a `oneOf` or `anyOf` are complete schemas under `alternatives`.
  _Json flat(Object? schema) {
    if (schema is! _Json) {
      return schema == false ? const {'not': true} : const {};
    }
    final known = _flat[schema];
    if (known != null) {
      return known;
    }
    // All references to a schema are that schema: recursion meets itself.
    final target = schema.length == 1 && schema[r'$ref'] is String
        ? object(schema)
        : schema;
    final flat = target.isEmpty || identical(target, schema)
        ? _complete(_gather(schema, const {}))
        : this.flat(target);
    return _flat[schema] = _flat[flat] = flat;
  }

  _Json _gather(Object? schema, Set<String> refs) {
    final part = {
      ..._map(schema == false ? const {'not': true} : schema),
    };
    final out = <String, Object?>{};
    final ref = part.remove(r'$ref');
    if (ref is String) {
      final target = refs.contains(ref) ? null : _follow(ref);
      target == null
          ? out[r'$ref'] = ref
          : _merge(out, _gather(target, {...refs, ref}));
    }
    for (final each in _list(part.remove('allOf'))) {
      _merge(out, _gather(each, refs));
    }
    final flagged = part.remove('nullable') == true;
    for (final keyword in const ['oneOf', 'anyOf']) {
      final choices = _list(part.remove(keyword));
      final rest = [
        for (final each in choices)
          if (_map(each)['type'] != 'null') each,
      ];
      final orNull = rest.length < choices.length;
      if (rest.length == 1) {
        final only = _gather(rest.single, refs);
        _merge(out, {...only, if (orNull) 'nullable': true});
      } else if (rest.isNotEmpty) {
        _merge(out, {
          'alternatives': [
            for (final each in rest)
              orNull
                  ? {
                      'allOf': [each],
                      'nullable': true,
                    }
                  : each,
          ],
        });
      }
    }
    if (part.remove('const') case final value?) {
      part['enum'] = [value];
    }
    if (part['type'] case final type?) {
      final types = {if (type is List) ...type else type};
      part['nullable'] = types.remove('null');
      part['type'] = types;
    }
    if (part['required'] case final List<Object?> names) {
      part['required'] = names.toSet();
    }
    _merge(out, part);
    if (flagged) {
      out['nullable'] = true;
    }
    return out;
  }

  /// Adds the demands of [part] to [out]: both hold.
  void _merge(_Json out, _Json part) {
    for (final MapEntry(:key, :value) in part.entries) {
      final had = out[key];
      out[key] = switch ((had, value)) {
        (null, _) => value,
        (final Set<Object?> a, final Set<Object?> b) =>
          key == 'required'
              ? {...a, ...b}
              : {
                  ...a.where((t) => _accepts(b, t)),
                  ...b.where((t) => _accepts(a, t)),
                },
        (final bool a, final bool b) => a && b,
        (final num a, final num b) =>
          _lower.contains(key) ? (a > b ? a : b) : (a < b ? a : b),
        (final List<Object?> a, final List<Object?> b) when key == 'enum' =>
          a.where(b.contains).toList(),
        (final _Json a, final _Json b) when key == 'properties' => {
          ...a,
          for (final MapEntry(key: name, value: schema) in b.entries)
            name: a.containsKey(name)
                ? {
                    'allOf': [a[name], schema],
                  }
                : schema,
        },
        (false, _) || (_, false) => false,
        (final _Json a, final _Json b) => {
          'allOf': [a, b],
        },
        _ => _same(had, value) ? had : [had, value],
      };
    }
  }

  /// The type the other keywords imply, and [schema]'s own demands added to
  /// each of its alternatives.
  _Json _complete(_Json schema) {
    final values = _list(schema['enum']);
    final implied = schema['properties'] != null
        ? 'object'
        : schema['items'] != null
        ? 'array'
        : values.isNotEmpty && values.every((v) => v is String)
        ? 'string'
        : values.isNotEmpty && values.every((v) => v is int)
        ? 'integer'
        : null;
    if (implied != null) {
      schema['type'] ??= {implied};
    }
    if (schema.remove('alternatives') case final List<Object?> choices) {
      final shared = {...schema};
      schema['alternatives'] = [
        for (final each in choices) _choice(shared, each),
      ];
    }
    return schema;
  }

  _Json _choice(_Json shared, Object? each) {
    final whole = {...shared};
    _merge(whole, _gather(each, const {}));
    // It is flat already, also when it is looked up again.
    return _flat[whole] = _complete(whole);
  }
}

/// Whether a value of [type] is one of [types].
bool _accepts(Set<Object?> types, Object? type) =>
    types.contains(type) || type == 'integer' && types.contains('number');

bool _same(Object? a, Object? b) => _text(a) == _text(b);
String _text(Object? value) =>
    jsonEncode(value, toEncodable: (v) => v is Set ? v.toList() : '$v');
String _names(Object? types) => (types! as Set).join('|');

final class _Comparison {
  _Comparison(this._old, this._now);

  final _Document _old;
  final _Document _now;
  List<(ApiRisk, String)> _found = [];

  /// The schema pairs being compared (a recursive schema meets itself) and
  /// those that gave no finding.
  final Set<(Object?, Object?, bool)> _open = {};
  Set<(Object?, Object?, bool)> _fine = {};

  static final RegExp _name = RegExp(r'\{([^{}]+)\}');
  static const _verbs = [
    'get', 'post', 'put', 'patch', 'delete', 'head', 'options', 'trace', //
  ];

  void _say(ApiRisk risk, String place, String what) =>
      _found.add((risk, '$place$what'));

  List<ApiFinding> run() {
    final (before, after) = (
      _map(_old.root['paths']),
      _map(_now.root['paths']),
    );
    // A path parameter's name is not part of the URL.
    String shape(String path) => path.replaceAll(_name, '{}');
    final byShape = {for (final path in after.keys) shape(path): path};
    final result = <ApiFinding>[];
    for (final path in before.keys) {
      final newPath = after.containsKey(path) ? path : byShape[shape(path)];
      final (was, now) = (_map(before[path]), _map(after[newPath]));
      for (final verb in _verbs.where(was.containsKey)) {
        final operation = _map(was[verb]);
        final found = _collect(() {
          if (now[verb] is! _Json) {
            _say(
              .breaking,
              '',
              '${newPath == null ? 'route' : 'method'} removed',
            );
          } else {
            _operation(path, newPath!, was, now, verb);
          }
        });
        final action = operation['x-daravel-action'] as String?;
        for (final (risk, message) in found) {
          result.add(
            ApiFinding(risk, verb.toUpperCase(), path, action, message),
          );
        }
      }
    }
    return result;
  }

  /// What [body] finds. Pairs found fine count as such afterwards only when
  /// it found nothing: until then "fine" may rest on a pair still open.
  List<(ApiRisk, String)> _collect(void Function() body) {
    final (found, fine) = (_found, _fine);
    _found = [];
    _fine = {...fine};
    body();
    final result = _found;
    _found = found;
    if (result.isNotEmpty) {
      _fine = fine;
    }
    return result;
  }

  void _operation(String path, String newPath, _Json was, _Json now, String v) {
    final (o, n) = (_map(was[v]), _map(now[v]));
    _security(o, n);
    _parameters(
      _parametersOf(_old, path, was, o),
      _parametersOf(_now, newPath, now, n),
    );
    _body(_old.object(o['requestBody']), _now.object(n['requestBody']));
    _responses(_map(o['responses']), _map(n['responses']));
  }

  // --- Requests -----------------------------------------------------------

  void _security(_Json o, _Json n) {
    // Each way in, as the definitions of the schemes it needs together.
    List<Set<String>> ways(_Document document, _Json operation) {
      final schemes = _map(
        _map(document.root['components'])['securitySchemes'],
      );
      return [
        for (final way in _list(
          operation['security'] ?? document.root['security'],
        ))
          {
            for (final MapEntry(:key, :value) in _map(way).entries) ...{
              _text({...document.object(schemes[key])}..remove('description')),
              for (final scope in _list(value)) 'scope $scope',
            },
          },
      ];
    }

    final (was, now) = (ways(_old, o), ways(_now, n));
    if (now.isEmpty || now.any((way) => way.isEmpty)) {
      return;
    }
    if (was.isEmpty || was.any((way) => way.isEmpty)) {
      _say(.breaking, '', 'authentication newly required');
    } else if (!was.every((way) => now.any(way.containsAll))) {
      _say(.breaking, '', 'authentication changed');
    }
  }

  Map<String, _Json> _parametersOf(
    _Document document,
    String path,
    _Json item,
    _Json operation,
  ) {
    final names = [for (final match in _name.allMatches(path)) match[1]];
    return {
      for (final raw in [
        ..._list(item['parameters']),
        ..._list(operation['parameters']),
      ])
        if (document.object(raw) case final each)
          switch (each['in']) {
            'path' => 'path ${names.indexOf('${each['name']}')}',
            'header' => 'header ${each['name']}'.toLowerCase(),
            final place => '$place ${each['name']}',
          }: each,
    };
  }

  void _parameters(Map<String, _Json> was, Map<String, _Json> now) {
    String place(_Json p) => '${p['in']} parameter "${p['name']}": ';
    for (final MapEntry(:key, value: n) in now.entries) {
      final o = was[key];
      final required = n['required'] == true;
      if (o == null) {
        if (required) {
          _say(.breaking, place(n), 'new and required');
        }
        continue;
      }
      if (required && o['required'] != true) {
        _say(.breaking, place(o), 'now required');
      }
      _schema(place(o), '', o['schema'], n['schema'], request: true);
    }
    for (final MapEntry(:key, value: o) in was.entries) {
      if (!now.containsKey(key)) {
        _say(.warning, place(o), _ignored);
      }
    }
  }

  static const _ignored = 'removed, so what old clients send is ignored';

  void _body(_Json o, _Json n) {
    const place = 'request body: ';
    // Daravel reads these into one input: a `file` rule turns a documented
    // JSON body into a multipart one, and JSON is still read.
    String kind(String type) => switch (_mime(type)) {
      'multipart/form-data' ||
      'application/x-www-form-urlencoded' => 'application/json',
      final other => other,
    };
    Map<String, Object?> contents(_Json body) => {
      for (final MapEntry(:key, :value) in _map(body['content']).entries)
        kind(key): _map(value)['schema'],
    };
    final (was, now) = (contents(o), contents(n));
    if (was.isEmpty && now.isNotEmpty) {
      was[now.keys.first] = const <String, Object?>{'type': 'object'};
    }
    if (o.isNotEmpty && o['required'] != true && n['required'] == true) {
      _say(.breaking, place, 'now required');
    }
    for (final MapEntry(key: type, value: schema) in was.entries) {
      if (now.isEmpty) {
        _say(.unknown, place, 'no longer documented');
      } else if (!now.containsKey(type)) {
        _say(.breaking, place, '$type no longer accepted');
      } else if (_open_(_old.flat(schema)) && _open_(_now.flat(now[type]))) {
        _say(.unknown, place, 'no rules declared, so a change is not seen');
      } else {
        _schema(place, '', schema, now[type], request: true);
      }
    }
  }

  /// `{"type": "object"}`, which a route without rules documents.
  bool _open_(_Json schema) =>
      schema.length <= 2 &&
      schema['type'] is Set &&
      _names(schema['type']) == 'object';

  static String _mime(String type) =>
      type.split(';').first.trim().toLowerCase();

  // --- Responses ----------------------------------------------------------

  void _responses(_Json was, _Json now) {
    bool success(String status) => RegExp('^[23]').hasMatch(status);
    // A status that has a body by definition and documents none: the route
    // declared no response, and the status itself is the default one.
    bool declared(String status, _Json response) =>
        _map(response['content']).isNotEmpty ||
        RegExp('^(20[45]|3)').hasMatch(status);
    final added = [
      for (final status in now.keys)
        if (success(status) && !was.containsKey(status)) status,
    ];
    for (final status in was.keys) {
      final place = 'response $status: ';
      final o = _old.object(was[status]);
      if (!success(status)) {
        if (!now.containsKey(status)) {
          // The client throws by the status it gets: it misses nothing.
          _say(.warning, place, 'removed');
        } else {
          _content(place, o, _now.object(now[status]));
        }
        continue;
      }
      final target = now.containsKey(status) ? status : added.firstOrNull;
      if (target == null) {
        _say(.breaking, place, 'removed');
        continue;
      }
      final n = _now.object(now[target]);
      final (known, stays) = (declared(status, o), declared(target, n));
      if (target != status) {
        known && stays
            ? _say(.breaking, place, 'status is now $target')
            : _say(
                .unknown,
                place,
                'status is now $target, and the ${known ? 'new' : 'old'} one '
                'was not declared',
              );
      }
      if (!known) {
        if (target == status) {
          _say(.unknown, place, 'body not declared, so a change is not seen');
        }
      } else if (!stays) {
        _say(.unknown, place, 'body no longer declared');
      } else {
        _content(place, o, n);
      }
    }
    for (final status in now.keys) {
      final place = 'response $status: ';
      if (!was.containsKey(status) && !success(status) && status != '401') {
        _say(.warning, place, 'new, so a request that worked can be refused');
      } else if (added.contains(status) && was.keys.any(now.containsKey)) {
        if (was.keys.where(success).every(now.containsKey)) {
          _say(.unknown, place, 'new next to the one old clients know');
        }
      }
    }
  }

  void _content(String place, _Json o, _Json n) {
    Map<String, Object?> contents(_Json response) => {
      for (final MapEntry(:key, :value) in _map(response['content']).entries)
        _mime(key): _map(value)['schema'],
    };
    final (was, now) = (contents(o), contents(n));
    for (final MapEntry(key: type, value: schema) in was.entries) {
      if (now.isEmpty) {
        _say(.breaking, place, 'body removed');
      } else if (!now.containsKey(type)) {
        _say(.breaking, place, '$type is now ${now.keys.join(', ')}');
      } else {
        _schema(place, '', schema, now[type], request: false);
      }
    }
  }

  // --- Schemas ------------------------------------------------------------

  void _schema(
    String place,
    String path,
    Object? was,
    Object? now, {
    required bool request,
  }) {
    final (o, n) = (_old.flat(was), _now.flat(now));
    final pair = (o, n, request);
    if (_fine.contains(pair) || !_open.add(pair)) {
      return;
    }
    final before = _found.length;
    _compare(place, path, o, n, request);
    _open.remove(pair);
    if (_found.length == before) {
      _fine.add(pair);
    }
  }

  void _compare(String place, String path, _Json o, _Json n, bool request) {
    final at = path.isEmpty ? place : '${place}field "$path" ';
    void say(ApiRisk risk, String what) => _say(risk, at, what);
    if (o[r'$ref'] ?? n[r'$ref'] case final ref?) {
      return say(.unknown, '$ref cannot be followed');
    }
    if (_open.length > 200) {
      return say(.unknown, 'nested too deep');
    }
    if (o['alternatives'] != null || n['alternatives'] != null) {
      return _alternatives(at, path, o, n, request);
    }
    for (final key in {...o.keys, ...n.keys}) {
      if (!_known.contains(key) && !key.startsWith('x-')) {
        // The same reference can name another schema now.
        if (!_same(o[key], n[key]) || _text(o[key]).contains(r'"$ref"')) {
          say(.unknown, '"$key" changed, which is not judged');
        }
      }
    }
    final (was, now) = (o['type'] as Set?, n['type'] as Set?);
    if (request ? was == null && now != null : was != null && now == null) {
      return say(
        .unknown,
        request
            ? 'type is now ${_names(now)}, the old document gave none'
            : 'type no longer documented',
      );
    }
    if (was != null && now != null) {
      final fits = request
          ? was.every((type) => _accepts(now, type))
          : now.every((type) => _accepts(was, type));
      if (!fits) {
        return say(
          .breaking,
          'type changed from ${_names(was)} to ${_names(now)}',
        );
      }
      if (request && o['nullable'] == true && n['nullable'] != true) {
        say(.breaking, 'no longer nullable');
      }
    }
    if (!request &&
        was != null &&
        o['nullable'] != true &&
        n['nullable'] == true) {
      say(.breaking, 'now nullable');
    }
    _format(say, o, n, request);
    _values(say, o, n, request);
    if (request) {
      _bounds(say, o, n);
    }
    _fields(place, path, say, o, n, request);
    if (o['items'] != null || n['items'] != null) {
      _schema(
        place,
        path.isEmpty ? '*' : '$path.*',
        o['items'],
        n['items'],
        request: request,
      );
    }
  }

  void _alternatives(String at, String path, _Json o, _Json n, bool request) {
    List<Object?> choices(_Json schema) =>
        schema['alternatives'] as List<Object?>? ?? [schema];
    final (was, now) = (choices(o), choices(n));
    // A request needs a place for all that was sent, a response a known
    // form for all that comes.
    final (each, others) = request ? (was, now) : (now, was);
    for (final (index, one) in each.indexed) {
      List<(ApiRisk, String)>? closest;
      for (final other in others) {
        final found = _collect(
          () => request
              ? _schema('', '', one, other, request: true)
              : _schema('', '', other, one, request: false),
        );
        found.removeWhere((f) => f.$1 == .warning);
        if (closest == null || found.length < closest.length) {
          closest = found;
        }
      }
      if (closest != null && closest.isNotEmpty) {
        final breaks = closest.where((f) => f.$1 == .breaking);
        _say(
          breaks.isEmpty ? .unknown : .breaking,
          at,
          'alternative ${index + 1} '
          '${request ? 'of the old document has no match' : 'is not known to old clients'} '
          '(closest: ${(breaks.firstOrNull ?? closest.first).$2})',
        );
      }
    }
  }

  void _format(
    void Function(ApiRisk, String) say,
    _Json o,
    _Json n,
    bool request,
  ) {
    // `password` only says how to show the field.
    Object? format(_Json s) => s['format'] == 'password' ? null : s['format'];
    final (was, now) = (format(o), format(n));
    if (was == 'binary' && now == 'binary') {
      final (a, b) = (o['description'], n['description']);
      if (request && b != null && a != b) {
        say(.unknown, 'description changed from ${_text(a)} to ${_text(b)}');
      }
    }
    if (_same(was, now) || (request ? now : was) == null) {
      return;
    }
    if (request) {
      return say(
        .breaking,
        was == null ? 'format $now added' : 'format changed from $was to $now',
      );
    }
    // The generated client parses a date and reads bytes; any other format
    // is a String to it.
    const dates = {'date', 'date-time'};
    final strict =
        was == 'binary' || dates.contains(was) && !dates.contains(now);
    say(
      strict ? .breaking : .warning,
      'format changed from $was to ${now ?? 'none'}',
    );
  }

  void _values(
    void Function(ApiRisk, String) say,
    _Json o,
    _Json n,
    bool request,
  ) {
    String list(Iterable<Object?> values) => values.map(_text).join(', ');
    final (was, now) = (o['enum'] as List?, n['enum'] as List?);
    if (request && now != null) {
      final gone = was?.where((v) => !now.contains(v)) ?? const <Object?>[];
      if (was == null) {
        say(.breaking, 'accepts only ${list(now)} now');
      } else if (gone.isNotEmpty) {
        say(.breaking, 'no longer accepts ${list(gone)}');
      }
    } else if (!request && was != null) {
      final added = now?.where((v) => !was.contains(v)) ?? const <Object?>[];
      if (now == null) {
        say(.warning, 'no longer limited to ${list(was)}');
      } else if (added.isNotEmpty) {
        say(.warning, 'new value ${list(added)}');
      }
    }
  }

  void _bounds(void Function(ApiRisk, String) say, _Json o, _Json n) {
    for (final key in const [..._lower, ..._upper]) {
      final (was, now) = (o[key], n[key]);
      if (now is! num) {
        continue;
      }
      final low = _lower.contains(key);
      final stricter = was is num
          ? (low ? now > was : now < was)
          // A length is never below 0.
          : !(low && now <= 0 && !key.endsWith('imum'));
      if (stricter) {
        say(.breaking, '$key is now $now (was ${was ?? 'none'})');
      }
    }
    final (was, now) = (o['pattern'], n['pattern']);
    if (now != null && !_same(was, now)) {
      was == null
          ? say(.breaking, 'pattern $now added')
          : say(.unknown, 'pattern changed from $was to $now');
    }
  }

  void _fields(
    String place,
    String path,
    void Function(ApiRisk, String) say,
    _Json o,
    _Json n,
    bool request,
  ) {
    final (was, now) = (_map(o['properties']), _map(n['properties']));
    String inside(String name) => path.isEmpty ? name : '$path.$name';
    void field(ApiRisk risk, Object? name, String what) =>
        _say(risk, place, 'field "${inside('$name')}" $what');
    final needed = o['required'] as Set? ?? const <Object?>{};
    final promised = n['required'] as Set? ?? const <Object?>{};
    final (rest, others) = (
      o['additionalProperties'],
      n['additionalProperties'],
    );
    if (request) {
      for (final name in promised.difference(needed)) {
        final known = was.containsKey(name);
        field(.breaking, name, known ? 'now required' : 'new and required');
      }
    }
    final undocumented = n['properties'] == null && others == null;
    if (undocumented && was.isNotEmpty) {
      return say(.unknown, 'fields no longer documented');
    }
    for (final MapEntry(key: name, value: schema) in was.entries) {
      if (now.containsKey(name)) {
        _schema(place, inside(name), schema, now[name], request: request);
      } else if (!request) {
        field(.breaking, name, 'removed');
      } else if (others is _Json) {
        _schema(place, inside(name), schema, others, request: true);
      } else {
        others == false
            ? field(.breaking, name, 'no longer accepted')
            : field(.warning, name, _ignored);
      }
    }
    if (!request) {
      for (final name in needed.difference(promised)) {
        if (now.containsKey(name) || !was.containsKey(name)) {
          field(.breaking, name, 'no longer required');
        }
      }
    }
    if (rest is _Json && others is _Json) {
      _schema(place, inside('*'), rest, others, request: request);
    } else if (!_same(rest, others) &&
        (request ? others : rest) != null &&
        (request ? others : rest) != true &&
        !(request && was.isNotEmpty)) {
      say(.unknown, 'other fields than the documented ones changed');
    }
  }
}
