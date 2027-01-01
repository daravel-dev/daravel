import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/middleware_chain.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// What a request goes through without a wait or a map, against plain lists
/// and maps of this file: headers, the scope, the middleware, the router.
void main() {
  byChance('headers are a list of names and values', 30, _headers);
  byChance('a scope is a map of types and names', 40, _scope);
  byChance('middleware is an onion', 150, _chain);
  byChance('a route is found as by reading the rules', 25, _router);
}

/// [text] in some case or other.
String _mixed(Random r, String text) => r.nextInt(3) > 0
    ? text
    : [for (final c in text.split('')) r.nextBool() ? c.toUpperCase() : c]
          .join();

/// Names in the order they came, each with its values.
final class _Fields {
  _Fields([_Fields? from]) {
    from?.all.forEach((name, values) => all[name] = [...values]);
  }

  final Map<String, List<String>> all = {};

  void set(String name, String value) {
    final held = all[name.toLowerCase()];
    if (held == null) {
      all[name.toLowerCase()] = [value];
    } else {
      held
        ..clear()
        ..add(value);
    }
  }

  void add(String name, String value) =>
      (all[name.toLowerCase()] ??= []).add(value);

  void remove(String name) => all.remove(name.toLowerCase());

  @override
  String toString() => '$all';
}

String _said(Headers headers) {
  final seen = <String, List<String>>{};
  headers.forEachList((name, values) => seen[name] = [...values]);
  return '$seen';
}

void _headers(Random r) {
  // More of them than are kept one after another, or a few again and again.
  final names = [
    ...['accept', 'host', 'x-a', 'x-b', 'etag', 'ba', 'ab', 'set-cookie'],
    if (r.nextBool())
      for (var i = 0; i < 20; i++) 'x-$i',
  ];
  final pairs = <(Headers, _Fields)>[];
  if (r.nextBool()) {
    // As the bytes of a request.
    final fields = _Fields();
    final bytes = BytesBuilder()..add([1, 2, 3]);
    final count = r.nextInt(24);
    for (var i = 0; i < count; i++) {
      final name = _mixed(r, oneOf(r, names));
      final value = oneOf(r, ['1', '', 'a b', 'é']);
      final lengths = ByteData(8)
        ..setUint32(0, name.length, Endian.little)
        ..setUint32(4, value.length, Endian.little);
      bytes
        ..add(lengths.buffer.asUint8List())
        ..add(latin1.encode(name))
        ..add(latin1.encode(value));
      fields.add(name, value);
    }
    pairs.add((
      Headers.unread(bytes.takeBytes(), from: 3, count: count),
      fields,
    ));
  } else {
    pairs.add((Headers(), _Fields()));
  }
  final done = <String>[];
  for (var i = 0; i < 50; i++) {
    final at = r.nextInt(pairs.length);
    final (headers, fields) = pairs[at];
    final name = _mixed(r, oneOf(r, names)), lower = name.toLowerCase();
    switch (r.nextInt(8)) {
      case 0 || 1:
        headers.set(name, '$i');
        fields.set(name, '$i');
        done.add('$at set $name');
      case 2 || 3:
        headers.add(name, '$i');
        fields.add(name, '$i');
        done.add('$at add $name');
      case 4:
        headers.remove(name);
        fields.remove(name);
        done.add('$at remove $name');
      case 5:
        headers.setOwn(lower, '$i');
        fields.set(lower, '$i');
        done.add('$at setOwn $name');
      case 6 when pairs.length < 4:
        pairs.add((headers.copy(), _Fields(fields)));
        done.add('$at copied');
      default:
        final held = fields.all[lower];
        expect(headers.first(name), held?.first, reason: '$name after $done');
        expect(headers.all(name), held ?? <String>[], reason: '$done');
        expect(headers.has(name), held != null, reason: '$name after $done');
    }
    for (final (headers, fields) in pairs) {
      expect(_said(headers), '$fields', reason: 'after $done');
    }
  }
}

final class _Box<T> {
  const _Box(this.number);
  final int number;
}

typedef _Kind = ({
  void Function(Scope scope, int number, String? name) put,
  int? Function(Scope scope, String? name) get,
});

_Kind _kind<T>() => (
  put: (scope, number, name) => scope.put(_Box<T>(number), name: name),
  get: (scope, name) => scope.get<_Box<T>>(name: name)?.number,
);

final List<_Kind> _kinds = [
  _kind<int>(), _kind<String>(), _kind<bool>(), _kind<double>(), //
  _kind<num>(), _kind<List<int>>(), _kind<List<String>>(), _kind<Symbol>(),
  _kind<Object>(), _kind<Object?>(), _kind<int?>(), _kind<Duration>(),
];

Future<void> _scope(Random r) => Container().runScoped('request', (c) async {
  Future<void> inside(int depth) async {
    final scope = Scope.current!;
    final held = <String, int>{};
    for (var i = 0; i < 40; i++) {
      final kind = r.nextInt(_kinds.length);
      final name = oneOf(r, [null, null, 'a', 'b']);
      if (r.nextBool()) {
        _kinds[kind].put(scope, i, name);
        held['$kind $name'] = i;
      } else if (depth < 2 && r.nextInt(12) == 0) {
        await Container.current.runScoped('job', (_) => inside(depth + 1));
      }
      expect(identical(Scope.current, scope), isTrue);
      expect(
        _kinds[kind].get(scope, name),
        held['$kind $name'],
        reason: '$kind $name of $held',
      );
    }
    for (var kind = 0; kind < _kinds.length; kind++) {
      for (final name in [null, 'a', 'b']) {
        expect(
          _kinds[kind].get(scope, name),
          held['$kind $name'],
          reason: '$kind $name of $held',
        );
      }
    }
  }

  await inside(0);
});

enum _Way { pass, answer, throwBefore, throwAfter, swap }

/// What one middleware does.
final class _Plan {
  _Plan(Random r, this.name)
    : way = r.nextInt(3) > 0 ? .pass : oneOf(r, _Way.values),
      isStep = r.nextBool(),
      waits = r.nextInt(4) == 0,
      copies = r.nextBool(),
      changes = [
        for (var i = r.nextInt(5); i > 0; i--)
          (r.nextInt(3), _mixed(r, 'x-${r.nextInt(18)}'), '$name$i'),
      ];

  final String name;
  final _Way way;
  final bool isStep, waits, copies;
  final List<(int, String, String)> changes;

  Response changed(Response from) {
    final to = copies ? from.withOwnHeaders(from.headers.copy()) : from;
    for (final (how, name, value) in changes) {
      switch (how) {
        case 0:
          to.headers.remove(name);
        case 1:
          to.headers.add(name, value);
        default:
          to.headers.set(name, value);
      }
    }
    return to;
  }

  void change(_Fields fields) {
    for (final (how, name, value) in changes) {
      switch (how) {
        case 0:
          fields.remove(name);
        case 1:
          fields.add(name, value);
        default:
          fields.set(name, value);
      }
    }
  }

  @override
  String toString() =>
      '$name ${way.name}${isStep ? ' step' : ''}${waits ? ' waits' : ''} '
      '$changes';
}

final class _Step implements MiddlewareStep {
  _Step(this.plan, this.log);

  final _Plan plan;
  final List<String> log;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @override
  FutureOr<Response?> before(Request request) =>
      plan.waits ? Future<void>.value().then((_) => _before()) : _before();

  Response? _before() {
    log.add('${plan.name}>');
    return switch (plan.way) {
      .throwBefore => throw StateError('${plan.name} before'),
      .answer => Response.text(plan.name),
      _ => null,
    };
  }

  @override
  Response after(Request request, Response response) {
    log.add('<${plan.name} ${response.status}');
    return plan.changed(switch (plan.way) {
      .throwAfter => throw StateError('${plan.name} after'),
      .swap => Response.text(plan.name, status: 202),
      _ => response,
    });
  }
}

/// The same as a plain middleware.
final class _Layer implements Middleware {
  _Layer(_Plan plan, List<String> log) : _step = _Step(plan, log);

  final _Step _step;

  @override
  Future<Response> handle(Request request, Next next) async =>
      await _step.before(request) ?? _step.after(request, await next(request));
}

Future<void> _chain(Random r) async {
  final plans = [
    for (var i = r.nextInt(8); i > 0; i--)
      _Plan(r, String.fromCharCode(96 + i)),
  ];
  final breaks = r.nextInt(6) == 0, waits = r.nextBool();
  final log = <String>[], wanted = <String>[];

  (int, String, _Fields) answered(int status, String text) => (
    status,
    text,
    _Fields()..set('content-type', 'text/plain; charset=utf-8'),
  );
  (int, String, _Fields) rescued(String what) {
    wanted.add('rescued $what');
    return answered(500, what);
  }

  (int, String, _Fields) go(int at) {
    if (at == plans.length) {
      return breaks ? rescued('core') : answered(200, 'body');
    }
    final plan = plans[at];
    wanted.add('${plan.name}>');
    if (plan.way == .throwBefore) return rescued('${plan.name} before');
    if (plan.way == .answer) return answered(200, plan.name);
    var response = go(at + 1);
    wanted.add('<${plan.name} ${response.$1}');
    if (plan.way == .throwAfter) return rescued('${plan.name} after');
    if (plan.way == .swap) response = answered(202, plan.name);
    plan.change(response.$3);
    return response;
  }

  final (status, text, fields) = go(0);
  final chain = MiddlewareChain(
    [
      for (final plan in plans)
        plan.isStep ? _Step(plan, log) : _Layer(plan, log),
    ],
    (request) {
      String body() => breaks ? throw StateError('core') : 'body';
      return waits ? Future(body) : body();
    },
    answer: (result, request) => Response.text('$result'),
    rescue: (error, stack, request) async {
      final what = '$error'.replaceFirst('Bad state: ', '');
      log.add('rescued $what');
      return Response.text(what, status: 500);
    },
  );
  // Twice: nothing of one request is left for the next one.
  for (var i = 0; i < 2; i++) {
    log.clear();
    final response = await chain.run(Request.fake());
    final headers = response.headers.copy()..remove('content-length');
    expect(log, wanted, reason: '$plans');
    expect(
      (response.status, await response.bodyText(), _said(headers)),
      (status, text, '$fields'),
      reason: '$plans',
    );
  }
}

void _router(Random r) {
  final router = Router();
  final rules = <(String, List<String>, String?)>[];
  final shapes = <String>{};
  for (var i = 0; i < 9; i++) {
    final method = oneOf(r, ['GET', 'GET', 'POST']);
    final rule = [
      for (var j = r.nextInt(4); j > 0; j--)
        r.nextInt(4) > 0 ? oneOf(r, ['a', 'b', 'x-y', '1']) : '{p$j}',
    ];
    final shape = rule.map((s) => s.startsWith('{') ? '{}' : s).join('/');
    if (shapes.add('$method $shape')) {
      final domain = r.nextInt(3) == 0 ? 'shop.test' : null;
      rules.add((method, rule, domain));
      final route = router.match(
        [method],
        '/${rule.join('/')}',
        (Request _) => null,
      );
      if (domain != null) route.domain(domain);
    }
  }
  router.compile(MiddlewareRegistry());
  for (var i = 0; i < 40; i++) {
    final method = oneOf(r, ['GET', 'POST', 'HEAD']);
    final host = oneOf(r, ['shop.test', 'localhost']);
    final asked = [
      for (final part in oneOf(r, rules).$2)
        part.startsWith('{') || r.nextInt(5) == 0
            ? oneOf(r, ['a', 'b', '1', 'é', 'c d'])
            : part,
    ];
    final path = '/${asked.map(Uri.encodeComponent).join('/')}';
    // Every rule that fits, and what it takes from the path.
    final fitting = <String, Map<String, String>>{
      for (final (of, rule, domain) in rules)
        if ((domain == null || domain == host) &&
            (of == method || of == 'GET' && method == 'HEAD') &&
            rule.length == asked.length &&
            [
              for (final (j, part) in rule.indexed)
                part.startsWith('{') || part == asked[j],
            ].every((fits) => fits))
          '/${rule.join('/')}': {
            for (final (j, part) in rule.indexed)
              if (part.startsWith('{'))
                part.substring(1, part.length - 1): asked[j],
          },
    };
    // The first place where two of them differ decides for the written one.
    final best = fitting.keys.toList()
      ..sort((a, b) => _rank(a).compareTo(_rank(b)));
    for (final ask in <RouteMatch<RouteEntry>? Function()>[
      () => router.lookupFor(
        Request.fake(method: method, path: path, headers: {'host': host}),
      ),
      () => router.lookup(method, path, host: host),
    ]) {
      RouteMatch<RouteEntry>? found;
      try {
        found = ask();
      } on HttpException catch (error) {
        expect(error.status, 405, reason: '$method $path of $rules');
      }
      expect(
        found?.value.path,
        best.firstOrNull,
        reason: '$method $path of $rules',
      );
      expect(
        found?.params,
        fitting[best.firstOrNull],
        reason: '$method $path of $rules',
      );
    }
  }
}

String _rank(String path) =>
    path.split('/').map((s) => s.startsWith('{') ? '1' : '0').join();
