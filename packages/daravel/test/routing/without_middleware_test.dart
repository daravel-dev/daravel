import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class Tagged implements Middleware {
  const Tagged(this.tag);
  final String tag;
  @override
  Future<Response> handle(Request request, Next next) async =>
      (await next(request)).withHeader('x-$tag', 'yes');
}

final class Other implements Middleware {
  const Other();
  @override
  Future<Response> handle(Request request, Next next) async =>
      (await next(request)).withHeader('x-other', 'yes');
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;

  final closure = FunctionalMiddleware((request, next) async {
    return (await next(request)).withHeader('x-closure', 'yes');
  });
  final keptClosure = FunctionalMiddleware((request, next) async {
    return (await next(request)).withHeader('x-kept', 'yes');
  });

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_without');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withMiddleware(
          (middleware) => middleware
            ..alias('tagged', const Tagged('a'))
            ..alias('other', const Other())
            ..alias('closure', closure)
            ..group('stack', const <Object>['tagged', 'other']),
        )
        .withRouting(
          web: (router) {
            router.group((r) {
              r.get('/all', (_) => 'x');
              r.get('/alias', (_) => 'x').withoutMiddleware(['tagged']);
              r.get('/group', (_) => 'x').withoutMiddleware(['stack']);
              r.get('/type', (_) => 'x').withoutMiddleware<Other>();
              r.get('/type-list', (_) => 'x').withoutMiddleware([Tagged]);
              r.get('/closure', (_) => 'x').withoutMiddleware(['closure']);
            }, middleware: ['stack', 'closure', keptClosure]);
          },
        )
        .create();
    await app.boot();
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<Set<String>> tags(String uri) async {
    final response = await client.get(uri);
    return {
      for (final name in ['a', 'other', 'closure', 'kept'])
        if (response.headers.first('x-$name') != null) name,
    };
  }

  test('without exclusions everything runs', () async {
    expect(await tags('/all'), {'a', 'other', 'closure', 'kept'});
  });

  test('an alias from an outer group', () async {
    expect(await tags('/alias'), {'other', 'closure', 'kept'});
  });

  test('a whole group', () async {
    expect(await tags('/group'), {'closure', 'kept'});
  });

  test('a type, written either way', () async {
    expect(await tags('/type'), {'a', 'closure', 'kept'});
    expect(await tags('/type-list'), {'other', 'closure', 'kept'});
  });

  test('a closure leaves alone, not all of them', () async {
    expect(await tags('/closure'), {'a', 'other', 'kept'});
  });

  whatAnExclusionNames();
}

// What an exclusion names. Each middleware below adds its label to [ran]
// when it runs, so a request tells what ran and in which order.

final List<String> ran = <String>[];

base class Rec implements Middleware {
  Rec(this.label);
  final String label;
  @override
  Future<Response> handle(Request request, Next next) {
    ran.add(label);
    return next(request);
  }
}

final class RecGlobal extends Rec {
  RecGlobal() : super('global');
}

final class RecA extends Rec {
  RecA(super.label);
}

final class RecB extends Rec {
  RecB(super.label);
}

final class RecC extends Rec {
  RecC(super.label);
}

/// Equal to another of its label.
final class RecEq extends Rec {
  RecEq(super.label);
  @override
  bool operator ==(Object other) => other is RecEq && other.label == label;
  @override
  int get hashCode => label.hashCode;
}

/// Says it equals any [Rec] of its label, whatever the class.
final class RecLoose extends Rec {
  RecLoose(super.label);
  @override
  bool operator ==(Object other) => other is Rec && other.label == label;
  @override
  int get hashCode => label.hashCode;
}

/// A class others extend.
base class RecParent extends Rec {
  RecParent(super.label);
}

final class RecChild extends RecParent {
  RecChild(super.label);
}

FunctionalMiddleware _closure(String label) =>
    FunctionalMiddleware((request, next) {
      ran.add(label);
      return next(request);
    });

final Rec fixed = RecC('fixed');
final Rec otherC = RecC('other-c');
final Rec instA = RecA('inst-a');
final Rec instA2 = RecA('inst-a2');
final Rec instB = RecB('inst-b');
final Rec eqX = RecEq('eq-x');
final Rec eqX2 = RecEq('eq-x');
final Rec eqY = RecEq('eq-y');
final FunctionalMiddleware fn = _closure('fn');
final FunctionalMiddleware fn2 = _closure('fn2');

/// The middleware groups of the test application.
final Map<String, List<Object>> groups = <String, List<Object>>{
  'g1': <Object>['a:1', 'b'],
  'g2': <Object>['g1', 'a:2', instB],
};

/// The class the factory of each alias builds.
const Map<String, Type> aliasClass = <String, Type>{
  'a': RecA,
  'a2': RecA,
  'b': RecB,
};

/// The aliases of one fixed instance.
final Map<String, Middleware> aliasInstance = <String, Middleware>{
  'fixed': fixed,
  'fn': fn,
  'fnb': fn2,
};

/// The label a factory gives: the alias and the parameters it received.
String _written(String alias, List<String> params) =>
    params.isEmpty ? alias : '$alias:${params.join(',')}';

void _recorders(MiddlewareRegistry middleware) {
  middleware
    ..use([RecGlobal()])
    ..aliasFactory('a', (params) => RecA(_written('a', params)))
    ..aliasFactory('a2', (params) => RecA(_written('a2', params)))
    ..aliasFactory('b', (params) => RecB(_written('b', params)));
  aliasInstance.forEach(middleware.alias);
  groups.forEach(middleware.group);
}

/// One row: the middleware of an outer group, of the group inside it and
/// of the route, what the route leaves out, and what a request runs.
typedef Row = ({
  String name,
  List<Object> outer,
  List<Object> inner,
  List<Object> route,
  List<Object> without,
  List<String> runs,
});

Row _row(
  String name, {
  List<Object> outer = const <Object>[],
  List<Object> inner = const <Object>[],
  List<Object> route = const <Object>[],
  List<Object> without = const <Object>[],
  required List<String> runs,
}) => (
  name: name,
  outer: outer,
  inner: inner,
  route: route,
  without: without,
  runs: runs,
);

final List<Row> table = <Row>[
  _row(
    'nothing left out: outer group, inner group, route',
    outer: ['a:1'],
    inner: ['b'],
    route: ['a:2'],
    runs: ['a:1', 'b', 'a:2'],
  ),
  _row(
    'an alias with parameters leaves out that entry of a group',
    outer: ['a:60,1'],
    route: ['a:1,1'],
    without: ['a:60,1'],
    runs: ['a:1,1'],
  ),
  _row(
    'an alias with parameters leaves out that entry of the route',
    outer: ['a:60,1'],
    route: ['a:1,1'],
    without: ['a:1,1'],
    runs: ['a:60,1'],
  ),
  _row(
    'an alias with parameters leaves the one without parameters',
    outer: ['a'],
    inner: ['b'],
    without: ['a:1', 'b:1'],
    runs: ['a', 'b'],
  ),
  _row(
    'an alias without parameters leaves out its class, whatever the '
    'parameters, the alias or the way it was declared',
    outer: ['a', 'a:1'],
    inner: ['a2:2', instA],
    route: ['b:1', 'a:3'],
    without: ['a'],
    runs: ['b:1'],
  ),
  _row(
    'another alias of the class with the same parameters is that entry',
    outer: ['a2:1', 'a:1'],
    route: ['a:2', 'a2:2'],
    without: ['a:1'],
    runs: ['a:2', 'a2:2'],
  ),
  _row(
    'spaces around a parameter: the entry is what the factory gets',
    outer: ['a:60, 1', 'a:60,1'],
    route: ['a:60,10', 'a: 60 , 1 '],
    without: ['a: 60 ,1'],
    runs: ['a:60,10'],
  ),
  _row(
    'other spellings of a parameter are other entries',
    outer: ['a:60,1.0', 'a:060,1', 'a:60', 'a:60,1,'],
    without: ['a:60,1'],
    runs: ['a:60,1.0', 'a:060,1', 'a:60', 'a:60,1,'],
  ),
  _row(
    'an alias with a colon and nothing after it has parameters',
    outer: ['a:', 'a'],
    without: ['a:'],
    runs: ['a'],
  ),
  _row(
    'an instance leaves out that instance',
    outer: [instA, instA2],
    route: ['a:1', 'a'],
    without: [instA],
    runs: ['inst-a2', 'a:1', 'a'],
  ),
  _row(
    'an instance leaves out an equal one of its class',
    outer: [eqX, eqY],
    route: [eqX2],
    without: [RecEq('eq-x')],
    runs: ['eq-y'],
  ),
  _row(
    'an instance leaves one of another class, also when they say they '
    'are equal',
    outer: [instA, RecLoose('inst-a')],
    route: ['a'],
    without: [RecLoose('inst-a')],
    runs: ['inst-a', 'a'],
  ),
  _row(
    'a type in the list leaves out its class',
    outer: ['a:1', instA, 'b'],
    route: ['a2', 'b:2'],
    without: [RecA],
    runs: ['b', 'b:2'],
  ),
  _row(
    'a type leaves the classes that extend it',
    outer: ['a:1', instB],
    without: [Rec],
    runs: ['a:1', 'inst-b'],
  ),
  _row(
    'a group name leaves out what each of its entries names',
    outer: ['g1'],
    inner: ['a:1', 'a:2', 'b:7'],
    route: [instB, 'a'],
    without: ['g1'],
    runs: ['a:2', 'a'],
  ),
  _row(
    'a group inside a group, and its instance',
    outer: ['g2', 'a:3', instA],
    route: [instB],
    without: ['g2'],
    runs: ['a:3', 'inst-a'],
  ),
  _row(
    'an entry a middleware group brought in',
    outer: ['g2'],
    without: ['a:2'],
    runs: ['a:1', 'b', 'inst-b'],
  ),
  _row(
    'an alias of one instance, with parameters: the instance runs once',
    outer: ['fixed', 'fixed:9'],
    route: ['fixed:8'],
    without: ['fixed:9'],
    runs: ['fixed'],
  ),
  _row(
    'an alias of one instance, without parameters: its class',
    outer: ['fixed', 'fixed:9'],
    route: [otherC],
    without: ['fixed'],
    runs: <String>[],
  ),
  _row(
    'the instance behind an alias',
    outer: ['fixed', 'fixed:9'],
    route: [otherC],
    without: [fixed],
    runs: ['other-c'],
  ),
  _row(
    'the alias of a closure leaves out that closure',
    outer: ['fn', fn2],
    route: ['fn:1'],
    without: ['fn'],
    runs: ['fn2'],
  ),
  _row(
    'the alias of a closure with parameters',
    outer: ['fn', fn2],
    route: ['fn:1'],
    without: ['fn:1'],
    runs: ['fn', 'fn2'],
  ),
  _row(
    'the alias of a closure with parameters leaves another closure with '
    'those parameters',
    outer: ['fn:1', 'fnb:1'],
    route: ['fnb'],
    without: ['fn:1'],
    runs: ['fn2'],
  ),
  _row('a closure itself', outer: ['fn', fn2], without: [fn2], runs: ['fn']),
  _row(
    'what is not on the route leaves everything',
    outer: ['a:1'],
    inner: [instA],
    route: ['fn'],
    without: ['b', 'a:2', 'a2:3', instB, instA2, RecC, fn2, 'fixed'],
    runs: ['a:1', 'inst-a', 'fn'],
  ),
  _row(
    'the same entry declared twice runs once, where it first comes',
    outer: ['a:1'],
    inner: ['b', 'a:1'],
    route: ['a:1'],
    runs: ['a:1', 'b'],
  ),
  _row(
    'the same parameters, spaced otherwise, are the same entry; others '
    'are another',
    outer: ['a:60,1'],
    route: ['a: 60 , 1', 'a:60', 'a2:60,1'],
    runs: ['a:60,1', 'a:60', 'a2:60,1'],
  ),
  _row(
    'a group named twice, and a member of it named again, run once',
    outer: ['g1'],
    inner: ['b', 'g2'],
    route: ['g1', 'a:2'],
    runs: ['a:1', 'b', 'a:2', 'inst-b'],
  ),
  _row(
    'an instance named twice, or an equal one of its class, runs once',
    outer: [instA, eqX],
    route: [instA, eqX2, eqY],
    runs: ['inst-a', 'eq-x', 'eq-y'],
  ),
  _row(
    'an instance and an alias that builds its class are two',
    outer: [instA, RecLoose('inst-a')],
    route: ['a', 'a'],
    runs: ['inst-a', 'inst-a', 'a'],
  ),
  _row(
    'an instance that says it equals one of another class is another '
    'middleware',
    outer: [RecLoose('inst-a')],
    route: [instA],
    runs: ['inst-a', 'inst-a'],
  ),
  _row(
    'two closures are two; one named twice runs once',
    outer: ['fn', fn2],
    route: [fn, 'fnb:3'],
    runs: ['fn', 'fn2'],
  ),
  _row(
    'the same entry declared twice is left out twice',
    outer: ['a:1', 'b'],
    inner: ['a:1'],
    route: ['a:1', 'a:2'],
    without: ['a:1'],
    runs: ['b', 'a:2'],
  ),
  _row(
    'the middleware of both groups and of the route',
    outer: ['a:1', 'b:1'],
    inner: ['a:1', 'b:2'],
    route: ['a:1', 'b:3'],
    without: ['a:1', 'b:2'],
    runs: ['b:1', 'b:3'],
  ),
  _row(
    'the global middleware stays',
    outer: ['a:1'],
    without: [RecGlobal, 'a:1'],
    runs: <String>[],
  ),
];

/// What the model knows of one middleware: the entry that names it, its
/// class, the parameters of its alias, the instance when it is a fixed
/// one, and its label.
typedef Leaf = ({
  Object entry,
  Type type,
  String? params,
  Middleware? instance,
  String label,
});

/// The middleware [entry] stands for, read from the tables above.
List<Leaf> leaves(Object entry) {
  if (entry is Middleware) {
    return [
      (
        entry: entry,
        type: entry.runtimeType,
        params: null,
        instance: entry,
        label: entry is Rec
            ? entry.label
            : (identical(entry, fn) ? 'fn' : 'fn2'),
      ),
    ];
  }
  final name = entry as String;
  if (groups[name] case final members?) {
    return [for (final member in members) ...leaves(member)];
  }
  final colon = name.indexOf(':');
  final alias = colon < 0 ? name : name.substring(0, colon);
  final params = colon < 0
      ? null
      : name.substring(colon + 1).split(',').map((p) => p.trim()).join(',');
  final instance = aliasInstance[alias];
  return [
    (
      entry: entry,
      type: instance?.runtimeType ?? aliasClass[alias]!,
      params: params,
      instance: instance,
      label: instance != null
          ? leaves(instance).single.label
          : (params == null ? alias : '$alias:$params'),
    ),
  ];
}

/// The rule: whether [without] names [leaf].
bool leftOut(Leaf leaf, List<Object> without) {
  for (final entry in without) {
    if (entry is Type) {
      if (leaf.type == entry) {
        return true;
      }
      continue;
    }
    for (final named in leaves(entry)) {
      // A closure is a class of its own.
      final sameClass = named.instance is FunctionalMiddleware
          ? identical(named.instance, leaf.instance)
          : named.type == leaf.type;
      if (named.entry is Middleware) {
        // An instance: itself, or an equal one of its class.
        if (identical(named.instance, leaf.instance) ||
            (leaf.instance != null &&
                named.type == leaf.type &&
                named.instance == leaf.instance)) {
          return true;
        }
      } else if (named.params == null) {
        // An alias without parameters: its class.
        if (sameClass) {
          return true;
        }
      } else if (sameClass && named.params == leaf.params) {
        // An alias with parameters: its class with those parameters.
        return true;
      }
    }
  }
  return false;
}

/// The rule of one middleware: whether a route runs [a] and [b] as one,
/// the same instance or an equal one of its class, or the same alias with
/// the same parameters.
bool sameMiddleware(Leaf a, Leaf b) {
  final (first, second) = (a.instance, b.instance);
  if (first != null &&
      second != null &&
      (identical(first, second) || (a.type == b.type && first == second))) {
    return true;
  }
  String alias(String entry) => entry.split(':').first;
  final (x, y) = (a.entry, b.entry);
  return x is String &&
      y is String &&
      alias(x) == alias(y) &&
      a.params == b.params;
}

/// Each of [declared] with the middleware it stands for and those of them
/// that run: not left out by [without], and not one an earlier entry
/// runs.
List<(Object, List<Leaf>, List<Leaf>)> modelKept(
  List<Object> declared,
  List<Object> without,
) {
  final seen = <Leaf>[];
  final result = <(Object, List<Leaf>, List<Leaf>)>[];
  for (final entry in declared) {
    final members = leaves(entry);
    final kept = <Leaf>[];
    for (final leaf in members) {
      if (leftOut(leaf, without) ||
          seen.any((earlier) => sameMiddleware(earlier, leaf))) {
        continue;
      }
      seen.add(leaf);
      kept.add(leaf);
    }
    result.add((entry, members, kept));
  }
  return result;
}

/// What a request runs after the global middleware, by the model.
List<String> modelRuns(List<Object> declared, List<Object> without) => [
  for (final (_, _, kept) in modelKept(declared, without))
    for (final leaf in kept) leaf.label,
];

/// The entries of what runs, by the model: one for each middleware, the
/// groups written out.
List<Object> modelRunningEntries(List<Object> declared, List<Object> without) =>
    [
      for (final (_, _, kept) in modelKept(declared, without))
        for (final leaf in kept) leaf.entry,
    ];

/// The entries a route shows, by the model: each entry as it is written,
/// a group that loses a member as the members it keeps.
List<Object> modelEntries(List<Object> declared, List<Object> without) => [
  for (final (entry, members, kept) in modelKept(declared, without))
    if (kept.length == members.length) entry else ...kept.map((l) => l.entry),
];

/// The routes of [app] by path.
Map<String, RouteEntry> _routes(Application app) => {
  for (final route in app.router.routes) route.path: route,
};

Future<(Application, Directory)> _boot(
  void Function(Router router) routes, {
  void Function(MiddlewareRegistry middleware)? middleware,
  void Function(AuthorizationGate gate)? policies,
  Map<String, String> env = const <String, String>{},
}) async {
  final base = Directory.systemTemp.createTempSync('daravel_without');
  var builder = Application.configure(basePath: base.path)
      .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
      .withLogLevel(LogLevel.critical)
      .withMiddleware(middleware ?? _recorders)
      .withRouting(web: routes);
  if (policies != null) {
    builder = builder.withPolicies(policies);
  }
  final app = builder.create();
  try {
    await app.boot();
  } on Object {
    base.deleteSync(recursive: true);
    rethrow;
  }
  return (app, base);
}

/// What a request to [uri] runs after the global middleware.
Future<List<String>> _runs(TestClient client, String uri) async {
  ran.clear();
  final response = await client.get(uri);
  expect(response.status, 200, reason: uri);
  expect(ran.first, 'global', reason: uri);
  return ran.sublist(1);
}

/// What can be declared on a route of the generated test, and what it can
/// leave out besides.
final List<Object> declarable = <Object>[
  'a',
  'a:',
  'a:1',
  'a:1,2',
  'a: 1 , 2',
  'a:2',
  'a2',
  'a2:1',
  'b',
  'b:1',
  'fixed',
  'fixed:1',
  'fn',
  'fn:1',
  'fnb',
  'fnb:1',
  'g1',
  'g2',
  instA,
  instA2,
  instB,
  eqX,
  eqX2,
  eqY,
  fn2,
];

final List<Object> excludable = <Object>[
  ...declarable,
  RecA,
  RecB,
  RecC,
  RecEq,
  Rec,
  RecGlobal,
  FunctionalMiddleware,
];

/// One generated route: its declarations, and the exclusions written
/// before and after the route's own middleware.
typedef Generated = ({
  List<Object> outer,
  List<Object> inner,
  List<Object> route,
  List<Object> withoutBefore,
  List<Object> withoutAfter,
});

List<Generated> generate(Random random, int count) {
  List<Object> some(List<Object> from, int most) => [
    for (var i = random.nextInt(most + 1); i > 0; i--)
      from[random.nextInt(from.length)],
  ];
  return [
    for (var i = 0; i < count; i++)
      (
        outer: some(declarable, 3),
        inner: some(declarable, 2),
        route: some(declarable, 3),
        withoutBefore: some(excludable, 2),
        withoutAfter: some(excludable, 2),
      ),
  ];
}

void whatAnExclusionNames() {
  group('what runs, by a request', () {
    late Application app;
    late Directory base;
    late TestClient client;

    setUpAll(() async {
      (app, base) = await _boot((router) {
        for (final (index, row) in table.indexed) {
          router.group((outer) {
            outer.group((inner) {
              inner
                  .get('/row/$index', (_) => 'ok')
                  .middleware(row.route)
                  .withoutMiddleware(row.without);
            }, middleware: row.inner);
          }, middleware: row.outer);
        }
      });
      client = TestClient(app);
    });

    tearDownAll(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    for (final (index, row) in table.indexed) {
      test(row.name, () async {
        expect(await _runs(client, '/row/$index'), row.runs);
      });
    }

    test('every row is what the model of the rule says', () {
      for (final row in table) {
        expect(
          modelRuns([...row.outer, ...row.inner, ...row.route], row.without),
          row.runs,
          reason: row.name,
        );
      }
    });

    test('each route shows the entries that run', () {
      final routes = _routes(app);
      for (final (index, row) in table.indexed) {
        final declared = [...row.outer, ...row.inner, ...row.route];
        final route = routes['/row/$index']!;
        expect(route.middlewareEntries, declared, reason: row.name);
        final shown = route.activeMiddlewareEntries;
        expect(shown, modelEntries(declared, row.without), reason: row.name);
        expect(
          [
            for (final entry in shown)
              for (final leaf in leaves(entry)) leaf.label,
          ],
          row.runs,
          reason: row.name,
        );
        expect(
          route.runningMiddlewareEntries,
          modelRunningEntries(declared, row.without),
          reason: row.name,
        );
      }
    });
  });

  group('what a route shows', () {
    test('the entries that run, a group that loses one written out', () async {
      final (app, base) = await _boot((router) {
        router.group((r) {
          r.get('/kept', (_) => 'ok');
          r.get('/own', (_) => 'ok').middleware(['b:1']).withoutMiddleware([
            'a:3',
            instA,
          ]);
          r.get('/group', (_) => 'ok').withoutMiddleware(['a:2']);
          r.get('/none', (_) => 'ok').withoutMiddleware(['g2', 'a']);
        }, middleware: ['g2', 'a:3', instA]);
      });
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      final routes = _routes(app);
      expect(routes['/kept']!.activeMiddlewareEntries, ['g2', 'a:3', instA]);
      expect(routes['/own']!.activeMiddlewareEntries, ['g2', 'b:1']);
      expect(routes['/group']!.activeMiddlewareEntries, [
        'a:1',
        'b',
        instB,
        'a:3',
        instA,
      ]);
      expect(routes['/none']!.activeMiddlewareEntries, isEmpty);
      // What was registered stays readable.
      expect(routes['/own']!.middlewareEntries, ['g2', 'a:3', instA, 'b:1']);
      expect(routes['/none']!.middlewareEntries, ['g2', 'a:3', instA]);
      // One entry for each middleware that runs, groups written out, also
      // g1 inside g2.
      expect(routes['/kept']!.runningMiddlewareEntries, [
        'a:1',
        'b',
        'a:2',
        instB,
        'a:3',
        instA,
      ]);
      expect(routes['/own']!.runningMiddlewareEntries, [
        'a:1',
        'b',
        'a:2',
        instB,
        'b:1',
      ]);
      expect(routes['/group']!.runningMiddlewareEntries, [
        'a:1',
        'b',
        instB,
        'a:3',
        instA,
      ]);
      expect(routes['/none']!.runningMiddlewareEntries, isEmpty);
    });

    test('before the routes compile, the entries as registered', () {
      final router = Router();
      final route = router
          .get('/x', (_) => 'ok')
          .middleware(['g2', 'a:1', 'b'])
          .withoutMiddleware(['a:1']);
      expect(route.activeMiddlewareEntries, ['g2', 'a:1', 'b']);
      expect(route.runningMiddlewareEntries, ['g2', 'a:1', 'b']);
    });

    test('the OpenAPI document describes the middleware that run', () async {
      const all = ['auth', 'can:read', 'throttle:60,1'];
      final (app, base) = await _boot((router) {
        router.group((r) {
          r.get('/guarded', (_) => 'ok');
          r.get('/open', (_) => 'ok').withoutMiddleware(all);
          r.get('/others', (_) => 'ok').withoutMiddleware([
            'auth:jwt',
            'can:write',
            'throttle:1,1',
          ]);
        }, middleware: all);
      });
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      final paths =
          buildOpenApi(app.router.routes)['paths']! as Map<String, Object?>;
      Map<String, Object?> operation(String path) =>
          (paths[path]! as Map<String, Object?>)['get']!
              as Map<String, Object?>;
      Iterable<String> errors(String path) =>
          (operation(path)['responses']! as Map<String, Object?>).keys.where(
            (status) => status != '200',
          );
      expect(operation('/guarded'), contains('security'));
      expect(errors('/guarded'), ['401', '403', '429']);
      expect(operation('/open'), isNot(contains('security')));
      expect(errors('/open'), isEmpty);
      expect(operation('/others'), contains('security'));
      expect(errors('/others'), ['401', '403', '429']);
    });

    test('the OpenAPI document looks into the middleware groups', () async {
      final (app, base) = await _boot(
        (router) {
          router
            ..group((r) {
              r.get('/whole', (_) => 'ok');
              r.get('/less', (_) => 'ok').withoutMiddleware(['throttle:60,1']);
              r.get('/none', (_) => 'ok').withoutMiddleware(['guarded']);
            }, middleware: ['guarded'])
            ..group((r) {
              r.get('/nested', (_) => 'ok');
              r.get('/nested-no-can', (_) => 'ok').withoutMiddleware([
                'can:read',
              ]);
            }, middleware: ['outer']);
        },
        middleware: (middleware) {
          _recorders(middleware);
          middleware
            ..group('guarded', const <Object>['auth', 'throttle:60,1'])
            ..group('inner', const <Object>['auth:api'])
            ..group('outer', const <Object>['inner', 'can:read']);
        },
        env: const {'API_DOCS': 'true'},
      );
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      final routes = _routes(app);
      // route:list keeps the group's name while the route keeps the group.
      expect(routes['/whole']!.activeMiddlewareEntries, ['guarded']);
      expect(routes['/less']!.activeMiddlewareEntries, ['auth']);
      void describesGroups(Map<String, Object?> document) {
        final paths = document['paths']! as Map<String, Object?>;
        Map<String, Object?> operation(String path) =>
            (paths[path]! as Map<String, Object?>)['get']!
                as Map<String, Object?>;
        Iterable<String> errors(String path) =>
            (operation(path)['responses']! as Map<String, Object?>).keys.where(
              (status) => status != '200',
            );
        expect(operation('/whole')['security'], operation('/less')['security']);
        expect(operation('/whole'), contains('security'));
        expect(errors('/whole'), ['401', '429']);
        expect(errors('/less'), ['401']);
        expect(operation('/none'), isNot(contains('security')));
        expect(errors('/none'), isEmpty);
        // A group inside a group.
        expect(operation('/nested'), contains('security'));
        expect(errors('/nested'), ['401', '403']);
        expect(operation('/nested-no-can'), contains('security'));
        expect(errors('/nested-no-can'), ['401']);
      }

      describesGroups(buildOpenApi(app.router.routes));
      // The live document of the application reads them the same way.
      final live = await TestClient(app).get('/docs/api.json');
      expect(live.status, 200);
      describesGroups(jsonDecode(live.body) as Map<String, Object?>);
    });

    test('the OpenAPI document calls no middleware factory', () async {
      var calls = 0;
      var compiled = false;
      final (app, base) = await _boot(
        (router) {
          router.group((r) {
            r.get('/counted', (_) => 'ok');
            r.get('/fewer', (_) => 'ok').withoutMiddleware(['counted:2']);
          }, middleware: ['counted:1', 'counted:2', 'stack']);
        },
        middleware: (middleware) {
          _recorders(middleware);
          middleware
            ..aliasFactory('counted', (params) {
              calls++;
              if (compiled) {
                throw StateError('a factory called after the compile');
              }
              return RecA('counted');
            })
            ..group('stack', const <Object>['auth', 'counted:3']);
        },
        env: const {'API_DOCS': 'true'},
      );
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      expect(calls, greaterThan(0));
      calls = 0;
      compiled = true;
      final client = TestClient(app);
      for (var i = 0; i < 2; i++) {
        final live = await client.get('/docs/api.json');
        expect(live.status, 200);
        final document = buildOpenApi(app.router.routes);
        expect(
          ((document['paths']! as Map)['/counted']! as Map)['get'],
          contains('security'),
        );
      }
      expect(calls, 0);
      expect(_routes(app)['/fewer']!.runningMiddlewareEntries, [
        'counted:1',
        'auth',
        'counted:3',
      ]);
    });
  });

  group('the calls on a route', () {
    late Application app;
    late Directory base;
    late TestClient client;

    setUpAll(() async {
      (app, base) = await _boot((router) {
        router.group((r) {
          r.get('/plain', (_) => 'ok');
          r.get('/first', (_) => 'ok').withoutMiddleware(['a:1', 'b']);
          r.get('/second', (_) => 'ok').withoutMiddleware(['a:2']);
          // Left out before it is declared, and declared again after.
          r
              .get('/before', (_) => 'ok')
              .withoutMiddleware(['a:1', 'a:3'])
              .middleware(['a:3', 'a:4', 'a:1']);
          r
              .get('/several', (_) => 'ok')
              .withoutMiddleware<RecB>(['a:1'])
              .withoutMiddleware(['a:2'])
              .middleware(['b:5', 'a:5']);
          r.get('/type', (_) => 'ok').withoutMiddleware<RecA>();
          r.get('/closures', (_) => 'ok').middleware([
            fn,
            fn2,
          ]).withoutMiddleware<FunctionalMiddleware>();
          r.get('/parent', (_) => 'ok').middleware([
            RecParent('parent'),
            RecChild('child'),
          ]).withoutMiddleware<RecParent>();
          r
              .get('/parent-list', (_) => 'ok')
              .middleware([RecParent('parent'), RecChild('child')])
              .withoutMiddleware([RecParent]);
        }, middleware: ['a:1', 'a:2', 'b']);
      });
      client = TestClient(app);
    });

    tearDownAll(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test(
      'an exclusion is the route\'s own: its siblings keep theirs',
      () async {
        expect(await _runs(client, '/plain'), ['a:1', 'a:2', 'b']);
        expect(await _runs(client, '/first'), ['a:2']);
        expect(await _runs(client, '/second'), ['a:1', 'b']);
        expect(await _runs(client, '/plain'), ['a:1', 'a:2', 'b']);
      },
    );

    test('an entry left out stays out, whenever it is declared', () async {
      expect(await _runs(client, '/before'), ['a:2', 'b', 'a:4']);
    });

    test('several calls add up, the type argument with the list', () async {
      expect(await _runs(client, '/several'), ['a:5']);
    });

    test('the type argument leaves out its class', () async {
      expect(await _runs(client, '/type'), ['b']);
    });

    test('the type of closures leaves out every closure', () async {
      expect(await _runs(client, '/closures'), ['a:1', 'a:2', 'b']);
    });

    test(
      'a type names its own class, not the classes that extend it',
      () async {
        expect(await _runs(client, '/parent'), ['a:1', 'a:2', 'b', 'child']);
        expect(await _runs(client, '/parent-list'), [
          'a:1',
          'a:2',
          'b',
          'child',
        ]);
      },
    );
  });

  test(
    'a route compiled again serves what the last compile resolved',
    () async {
      final (app, base) = await _boot((router) {
        // A binder makes the kernel serve the list with the bindings in it.
        router
          ..bind('id', (value, _) => value)
          ..get(
            '/bound/{id}',
            (_) => 'ok',
          ).middleware(['a:1']).withoutMiddleware(['a:2']);
      });
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      final client = TestClient(app);
      expect(app.router.hasBindings, isTrue);
      expect(await _runs(client, '/bound/1'), ['a:1']);
      _routes(app)['/bound/{id}']!.middleware(['a:2', 'b:3']);
      app.router.compile(app.middleware);
      expect(await _runs(client, '/bound/1'), ['a:1', 'b:3']);
    },
  );

  test('a route compiled again shows what the last compile resolved', () async {
    final (app, base) = await _boot((router) {
      router.group((r) {
        r.get('/again', (_) => 'ok').middleware(['g1']);
      }, middleware: ['a:1']);
    });
    addTearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });
    final client = TestClient(app);
    final route = _routes(app)['/again']!;
    // The a:1 of g1 is the group's: it runs once.
    expect(route.runningMiddlewareEntries, ['a:1', 'b']);
    expect(route.activeMiddlewareEntries, ['a:1', 'b']);
    expect(await _runs(client, '/again'), ['a:1', 'b']);
    route.middleware(['a:9']).withoutMiddleware(['b']);
    app.router.compile(app.middleware);
    expect(route.runningMiddlewareEntries, ['a:1', 'a:9']);
    expect(route.activeMiddlewareEntries, ['a:1', 'a:9']);
    expect(await _runs(client, '/again'), ['a:1', 'a:9']);
  });

  group('an alias names the class it builds', () {
    // Laravel's rule too (Router::resolveMiddleware compares the class an
    // alias maps to). These pin it: changing it is a decision.
    late Application app;
    late Directory base;
    late TestClient client;

    setUpAll(() async {
      (app, base) = await _boot(
        (router) {
          router
            ..group((r) {
              r.get('/auth/plain', (_) => 'ok');
              r.get('/auth/admin-only', (_) => 'ok').withoutMiddleware([
                'auth.admin',
              ]);
            }, middleware: ['auth'])
            ..group((r) {
              r.get('/throttle/plain', (_) => 'ok');
              r.get('/throttle/strict', (_) => 'ok').withoutMiddleware([
                'throttle.strict:2,1',
              ]);
            }, middleware: ['throttle:2,1']);
        },
        middleware: (middleware) {
          _recorders(middleware);
          middleware
            ..alias('auth.admin', const AuthenticateMiddleware(['admin']))
            ..aliasFactory('throttle.strict', ThrottleMiddleware.fromParams);
        },
      );
      client = TestClient(app);
    });

    tearDownAll(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('a bare alias registered as one configured instance leaves out '
        'every middleware of its class', () async {
      final routes = _routes(app);
      expect(
        routes['/auth/plain']!.resolvedMiddleware
            .whereType<AuthenticateMiddleware>(),
        hasLength(1),
      );
      final adminOnly = routes['/auth/admin-only']!;
      expect(adminOnly.activeMiddlewareEntries, isEmpty);
      expect(adminOnly.resolvedMiddleware, isEmpty);
      expect(await _runs(client, '/auth/admin-only'), isEmpty);
    });

    test('two aliases of one class with the same parameters name each '
        'other\'s entries', () async {
      final strict = _routes(app)['/throttle/strict']!;
      expect(strict.activeMiddlewareEntries, isEmpty);
      for (var i = 0; i < 4; i++) {
        final response = await client.get('/throttle/strict');
        expect(response.status, 200);
        expect(response.headers.first('x-ratelimit-limit'), isNull);
      }
      final limited = [
        for (var i = 0; i < 3; i++)
          (await client.get('/throttle/plain')).status,
      ];
      expect(limited, [200, 200, 429]);
    });
  });

  test('the priority list orders what is left', () async {
    final (app, base) = await _boot(
      (router) {
        router.group((r) {
          r.get('/all', (_) => 'ok');
          r.get('/one', (_) => 'ok').withoutMiddleware(['b:1']);
        }, middleware: ['a:1', 'b:1', 'a:2', 'b:2']);
      },
      middleware: (middleware) {
        _recorders(middleware);
        middleware.priority([RecB]);
      },
    );
    addTearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });
    final client = TestClient(app);
    expect(await _runs(client, '/all'), ['b:1', 'b:2', 'a:1', 'a:2']);
    expect(await _runs(client, '/one'), ['b:2', 'a:1', 'a:2']);
  });

  group('the framework aliases', () {
    late Application app;
    late Directory base;
    late TestClient client;

    setUp(() async {
      (app, base) = await _boot(
        (router) {
          router.group((r) {
            r.get('/throttle/all', (_) => 'ok').middleware(['throttle:1,1']);
            r
                .get('/throttle/one', (_) => 'ok')
                .middleware(['throttle:1,1'])
                .withoutMiddleware(['throttle:60,1']);
            r
                .get('/throttle/sixty', (_) => 'ok')
                .middleware(['throttle:1,1'])
                .withoutMiddleware(['throttle:1,1']);
            r
                .get('/throttle/none', (_) => 'ok')
                .middleware(['throttle:1,1'])
                .withoutMiddleware(['throttle']);
          }, middleware: ['throttle:60,1']);
          router.group((r) {
            r.get('/can/both', (_) => 'ok').middleware(['can:write']);
            r
                .get('/can/write', (_) => 'ok')
                .middleware(['can:write'])
                .withoutMiddleware(['can:read']);
            r
                .get('/can/read', (_) => 'ok')
                .middleware(['can:write'])
                .withoutMiddleware(['can:write']);
            r.get('/can/none', (_) => 'ok').middleware([
              'can:write',
            ]).withoutMiddleware<AuthorizeMiddleware>();
          }, middleware: ['can:read']);
        },
        policies: (gate) => gate
          ..define('read', (_, _) => true)
          ..define('write', (_, _) => false),
      );
      client = TestClient(app);
    });

    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('throttle:60,1 left out, throttle:1,1 still limits', () async {
      final first = await client.get('/throttle/one');
      final second = await client.get('/throttle/one');
      expect([first.status, second.status], [200, 429]);
      expect(first.headers.first('x-ratelimit-limit'), '1');
    });

    test('throttle:1,1 left out, throttle:60,1 still counts', () async {
      for (var i = 0; i < 3; i++) {
        final response = await client.get('/throttle/sixty');
        expect(response.status, 200);
        expect(response.headers.first('x-ratelimit-limit'), '60');
        expect(response.headers.first('x-ratelimit-remaining'), '${59 - i}');
      }
    });

    test('throttle without parameters leaves out every throttle', () async {
      for (var i = 0; i < 3; i++) {
        final response = await client.get('/throttle/none');
        expect(response.status, 200);
        expect(response.headers.first('x-ratelimit-limit'), isNull);
      }
    });

    test('can:read left out, can:write still refuses', () async {
      expect((await client.get('/can/both')).status, 403);
      expect((await client.get('/can/write')).status, 403);
    });

    test('can:write left out, can:read still decides', () async {
      expect((await client.get('/can/read')).status, 200);
    });

    test('the type of can leaves out every can', () async {
      expect((await client.get('/can/none')).status, 200);
    });
  });

  test(
    'an alias that builds nothing without parameters cannot be left out '
    'without them: the error names the route and the forms that work',
    () async {
      await expectLater(
        _boot((router) {
          router.group((r) {
            r.post('/posts', (_) => 'ok').withoutMiddleware(['can']);
          }, middleware: ['can:read', 'can:write']);
        }),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            allOf(
              contains('Route [POST /posts] cannot leave out [can]'),
              contains('(can: middleware requires an ability'),
              contains('.withoutMiddleware<AuthorizeMiddleware>()'),
              contains("'can:ability'"),
              isNot(contains('Invalid argument(s)')),
            ),
          ),
        ),
      );
    },
  );

  group('when a factory fails on what withoutMiddleware names', () {
    /// What the compile throws when the route leaves out [without].
    Future<Object> compileError(List<Object> without) async {
      try {
        final (app, base) = await _boot(
          (router) {
            router.get('/x', (_) => 'ok').withoutMiddleware(without);
          },
          middleware: (middleware) {
            _recorders(middleware);
            middleware
              ..aliasFactory(
                'strict',
                (params) => params.isEmpty
                    ? throw ArgumentError('strict: needs a level')
                    : RecA('strict'),
              )
              ..aliasFactory('third', (params) => RecA(params[3]))
              ..aliasFactory(
                'number',
                (params) => RecA('${int.parse(params.first)}'),
              )
              ..aliasFactory(
                'coded',
                (params) =>
                    params.isEmpty ? throw ArgumentError(42) : RecA('coded'),
              )
              ..group('checks', const <Object>['a:1', 'strict']);
          },
        );
        await app.shutdown();
        base.deleteSync(recursive: true);
      } on Object catch (error) {
        return error;
      }
      fail('the routes compiled');
    }

    test('an alias refusing with an ArgumentError: the error names the '
        'route, the alias and the forms that work', () async {
      final error = await compileError(['strict']);
      expect(error.runtimeType, ArgumentError);
      expect(
        '${(error as ArgumentError).message}',
        allOf(
          contains('Route [GET|HEAD /x] cannot leave out [strict]'),
          contains('(strict: needs a level)'),
          contains("'strict:parameters'"),
          isNot(contains('Invalid argument(s)')),
        ),
      );
    });

    test('an ArgumentError whose message is not text: the cause is the '
        'error as it prints', () async {
      final error = await compileError(['coded']);
      expect(error.runtimeType, ArgumentError);
      expect(
        '${(error as ArgumentError).message}',
        allOf(
          contains('Route [GET|HEAD /x] cannot leave out [coded]'),
          contains('(Invalid argument(s): 42)'),
        ),
      );
    });

    test('a member of a group name: its own error, as it is', () async {
      final error = await compileError(['checks']);
      expect(error.runtimeType, ArgumentError);
      expect('${(error as ArgumentError).message}', 'strict: needs a level');
    });

    test('a RangeError passes through as it is', () async {
      final error = await compileError(['third:1']);
      expect(error, isA<RangeError>());
      expect('$error', isNot(contains('cannot leave out')));
    });

    test('an Exception passes through with its type', () async {
      final error = await compileError(['number:abc']);
      expect(error, isA<FormatException>());
      expect('$error', isNot(contains('cannot leave out')));
    });
  });

  test(
    'an unknown alias or group is refused when the routes compile',
    () async {
      await expectLater(
        _boot((router) {
          router.get('/x', (_) => 'ok').withoutMiddleware(['nope:1']);
        }),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Unknown middleware alias or group [nope:1]'),
          ),
        ),
      );
    },
  );

  group('generated routes against the model of the rule', () {
    for (final seed in [20261201, 7, 4242]) {
      test('seed $seed', () async {
        final routes = generate(Random(seed), 300);
        final (app, base) = await _boot((router) {
          for (final (index, route) in routes.indexed) {
            router.group((outer) {
              outer.group((inner) {
                // The exclusions are written before the route's own
                // middleware, after it, or both.
                final entry = inner.get('/generated/$index', (_) => 'ok');
                if (route.withoutBefore.isNotEmpty) {
                  entry.withoutMiddleware(route.withoutBefore);
                }
                entry.middleware(route.route);
                if (route.withoutAfter.isNotEmpty) {
                  entry.withoutMiddleware(route.withoutAfter);
                }
              }, middleware: route.inner);
            }, middleware: route.outer);
          }
        });
        addTearDown(() async {
          await app.shutdown();
          base.deleteSync(recursive: true);
        });
        final client = TestClient(app);
        final compiled = _routes(app);
        var leftOutSome = 0;
        var keptSome = 0;
        for (final (index, route) in routes.indexed) {
          final declared = [...route.outer, ...route.inner, ...route.route];
          final without = [...route.withoutBefore, ...route.withoutAfter];
          final expected = modelRuns(declared, without);
          expect(
            compiled['/generated/$index']!.activeMiddlewareEntries,
            modelEntries(declared, without),
            reason: 'route $index declares $declared and leaves out $without',
          );
          expect(
            compiled['/generated/$index']!.runningMiddlewareEntries,
            modelRunningEntries(declared, without),
            reason: 'route $index declares $declared and leaves out $without',
          );
          final all = modelRuns(declared, const <Object>[]);
          if (expected.length < all.length) {
            leftOutSome++;
            if (expected.isNotEmpty) {
              keptSome++;
            }
          }
          expect(
            await _runs(client, '/generated/$index'),
            expected,
            reason: 'route $index declares $declared and leaves out $without',
          );
        }
        // The routes are worth running: many lose some middleware and
        // keep the rest.
        expect(leftOutSome, greaterThan(60));
        expect(keptSome, greaterThan(40));
      });
    }
  });
}
