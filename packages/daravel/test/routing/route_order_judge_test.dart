import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Which route answers, by the rule of `docs/guide/routing.md` and without a
/// tree: segment by segment fixed text goes before a parameter, and a
/// parameter before one that takes the rest; of routes that are equal in
/// that, the first registered whose constraints accept. Routes that match
/// only where a parameter takes several segments come after all the others.
/// The names of the parameters have no part in it.
void main() {
  test(
    'the answer is that of the rule, whatever the parameters are called',
    () {
      final random = Random(20261230);
      for (var set = 0; set < 4000; set++) {
        final routes = [
          for (var i = 1 + random.nextInt(7); i > 0; i--) _Route.any(random),
        ];
        final renamed = [for (final route in routes) route.renamed(random)];
        final router = _compiled(routes);
        final other = _compiled(renamed);
        for (var i = 0; i < 12; i++) {
          final path = _path(random);
          final expected = _judge(routes, path);
          final reason = '$path of\n${routes.join('\n')}';
          expect(_answer(router, routes, path), expected, reason: reason);
          expect(
            _answer(other, renamed, path),
            expected,
            reason: '$path of\n${renamed.join('\n')}\nthat were $reason',
          );
        }
      }
    },
  );
}

const _words = ['a', 'b', '7', 'edit'];
const _names = ['id', 'slug', 'x', 'y', 'z'];
const _patterns = [r'[0-9]+', '[ab]+', '[ab/]+', '.+', '.*'];

/// A segment of a route: fixed [text], or a parameter where that is null.
typedef _Part = ({String? text, String name, String? pattern, bool isRest});

final class _Route {
  _Route(this.parts);

  factory _Route.any(Random random) {
    final names = [..._names]..shuffle(random);
    final length = random.nextInt(5);
    return _Route([
      for (var i = 0; i < length; i++)
        (
          text: random.nextBool() ? _words[random.nextInt(4)] : null,
          name: names[i],
          pattern: random.nextInt(5) < 2 ? _patterns[random.nextInt(5)] : null,
          isRest: i == length - 1 && random.nextInt(4) == 0,
        ),
    ]);
  }

  final List<_Part> parts;

  _Route renamed(Random random) {
    final names = [..._names]..shuffle(random);
    return _Route([
      for (final (i, part) in parts.indexed)
        (
          text: part.text,
          name: names[i],
          pattern: part.pattern,
          isRest: part.isRest,
        ),
    ]);
  }

  String get path =>
      '/${[for (final p in parts) p.text ?? (p.isRest ? '{${p.name}*}' : '{${p.name}}')].join('/')}';

  @override
  String toString() =>
      '$path ${{for (final p in parts)
        if (p.text == null && p.pattern != null) p.name: p.pattern}}';
}

String _path(Random random) {
  final segments = [
    for (var i = random.nextInt(7); i > 0; i--)
      switch (random.nextInt(24)) {
        0 => '',
        1 => 'a%2Fb',
        2 => '%61',
        final n => _words[n % 4],
      },
  ];
  return '/${segments.join('/')}';
}

Router _compiled(List<_Route> routes) {
  final router = Router();
  for (final (i, route) in routes.indexed) {
    final entry = router.get(route.path, (_) => null).name('$i');
    for (final part in route.parts) {
      if (part.text == null && part.pattern != null) {
        entry.where(part.name, part.pattern!);
      }
    }
  }
  return router..compile(MiddlewareRegistry());
}

/// The number of the route and what its parameters took, in their order.
String _answer(Router router, List<_Route> routes, String path) {
  final match = router.lookup('GET', path);
  if (match == null) {
    return 'none';
  }
  final number = int.parse(match.value.routeName!);
  final values = [
    for (final part in routes[number].parts)
      if (part.text == null) ?match.params[part.name],
  ];
  expect(match.params, hasLength(values.length));
  return '$number $values';
}

/// One way for a route to have a path: for each segment of the path 0 where
/// it is fixed text, 1 a parameter, 2 one that takes more.
typedef _Way = ({List<int> ranks, List<String> values});

String _judge(List<_Route> routes, String path) {
  // Slashes at the end make no difference.
  final trimmed = path.replaceFirst(RegExp(r'/+$'), '');
  final segments = trimmed.isEmpty
      ? <String>[]
      : trimmed.substring(1).split('/');
  for (final several in [false, true]) {
    (int, List<_Way>)? best;
    for (final (number, route) in routes.indexed) {
      final ways = several
          ? _severalWays(route.parts, segments)
          : [?_plainWay(route.parts, segments)];
      if (ways.isEmpty) {
        continue;
      }
      if (best == null || _compare(_least(ways), _least(best.$2)) < 0) {
        best = (number, ways);
      }
    }
    if (best case (final number, final ways)) {
      // The first of its parameters that can takes them.
      return '$number ${ways.first.values}';
    }
  }
  return 'none';
}

List<int> _least(List<_Way> ways) => ways
    .map((way) => way.ranks)
    .reduce((one, other) => _compare(other, one) < 0 ? other : one);

int _compare(List<int> one, List<int> other) {
  for (var i = 0; i < min(one.length, other.length); i++) {
    if (one[i] != other[i]) {
      return one[i] - other[i];
    }
  }
  return 0;
}

bool _holds(_Part part, String value) =>
    part.pattern == null || RegExp('^(?:${part.pattern})\$').hasMatch(value);

/// Each parameter one segment, the wildcard the rest without the empty ones.
_Way? _plainWay(List<_Part> parts, List<String> segments) {
  final ranks = <int>[];
  final values = <String>[];
  for (final (i, part) in parts.indexed) {
    if (part.text == null && part.isRest) {
      final rest = segments.skip(i).where((s) => s.isNotEmpty);
      final value = rest.map(Uri.decodeComponent).join('/');
      return rest.isEmpty || !_holds(part, value)
          ? null
          : (ranks: [...ranks, 2], values: [...values, value]);
    }
    if (i >= segments.length || !_takes(part, segments[i])) {
      return null;
    }
    ranks.add(part.text == null ? 1 : 0);
    if (part.text == null) {
      values.add(Uri.decodeComponent(segments[i]));
    }
  }
  return parts.length == segments.length
      ? (ranks: ranks, values: values)
      : null;
}

bool _takes(_Part part, String segment) =>
    segment.isNotEmpty &&
    (part.text == null
        ? _holds(part, Uri.decodeComponent(segment))
        : part.text == segment);

/// One parameter whose constraint allows a slash takes all that the path has
/// more, empty segments too, and each of the others one.
List<_Way> _severalWays(List<_Part> parts, List<String> segments) {
  if (parts.isEmpty || parts.last.text == null && parts.last.isRest) {
    return const [];
  }
  if (segments.isEmpty) {
    // `/` for `/{any}` whose constraint takes an empty text.
    return parts.length == 1 &&
            parts[0].pattern == '.*' &&
            parts[0].text == null
        ? const [(ranks: <int>[], values: <String>[])]
        : const [];
  }
  final more = segments.length - parts.length;
  final ways = <_Way>[];
  for (final (at, wide) in parts.indexed) {
    if (more < 1 ||
        wide.text != null ||
        !const ['[ab/]+', '.+', '.*'].contains(wide.pattern)) {
      continue;
    }
    final taken = segments.sublist(at, at + more + 1);
    final value = taken.map(Uri.decodeComponent).join('/');
    final others = [...segments.take(at), ...segments.skip(at + more + 1)];
    final rest = [...parts]..removeAt(at);
    if (taken.every((segment) => segment.isEmpty) ||
        !_holds(wide, value) ||
        [for (final (i, part) in rest.indexed) _takes(part, others[i])]
            .contains(false)) {
      continue;
    }
    final values = [
      for (final (i, part) in rest.indexed)
        if (part.text == null) Uri.decodeComponent(others[i]),
    ];
    final ranks = [for (final part in rest) part.text == null ? 1 : 0];
    ways.add((
      ranks: ranks..insertAll(at, [for (final _ in taken) 2]),
      values: values
        ..insert(
          parts.take(at).where((part) => part.text == null).length,
          value,
        ),
    ));
  }
  return ways;
}
