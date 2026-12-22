import '../http/error_report.dart' show Solution;
import '../foundation/nearest_name.dart';
import 'domain_pattern.dart';
import 'radix_tree.dart';
import 'route_entry.dart';
import 'route_explanation.dart';
import 'router.dart';

/// The `APP_DEBUG` help for a request no route of [router] answers: the
/// routes nearest to [path], with the constraint a path of the right shape
/// does not meet.
List<Solution> routeNotFoundSolutions(
  Router router,
  String method,
  String path, {
  String? host,
}) {
  // By path and domain: `/users` counts once, with each of its methods.
  final places = <String, List<RouteEntry>>{};
  for (final route in _nearest(router, method, path, host)) {
    final place = _place(route);
    if (places.length == _mostPlaces && !places.containsKey(place)) {
      continue;
    }
    (places[place] ??= []).add(route);
  }
  if (places.isEmpty) {
    return const <Solution>[
      Solution(
        'No route is near this path',
        description: 'route:list shows every route.',
        command: _list,
      ),
    ];
  }
  // Why a route of the right shape does not answer.
  final refused = {
    for (final candidate in router.candidates(method, path, host: host))
      if (candidate.rejection == RouteRejection.constraint)
        candidate.route: candidate,
  };
  String line(RouteEntry route) {
    final why = refused[route];
    return why == null
        ? _label(route)
        : '${_label(route)}, where {${why.parameter}} must match '
              '${_shown(why.pattern!)}';
  }

  final routes = [for (final routes in places.values) ...routes];
  return <Solution>[
    Solution(
      'Did you mean ${places.keys.first}?',
      description:
          '${routes.length == 1 ? 'The nearest route' : 'The nearest routes'}: '
          '${_listed(routes, line)}.',
      command: _list,
    ),
  ];
}

/// The `APP_DEBUG` help for a request whose [path] has routes, but none for
/// its [method]: the [allowed] methods, and the routes that have them.
List<Solution> methodNotAllowedSolutions(
  Router router,
  String method,
  String path,
  List<String> allowed, {
  String? host,
}) {
  final routes = [
    for (final candidate in router.candidates(method, path, host: host))
      if (candidate.rejection == RouteRejection.method) candidate.route,
  ];
  final methods = allowed.length < 2
      ? allowed.join()
      : '${allowed.take(allowed.length - 1).join(', ')} or ${allowed.last}';
  return <Solution>[
    Solution(
      'Use $methods',
      description:
          '${routes.length == 1 ? 'The route' : 'The routes'} of this path: '
          '${_listed(routes, _label)}.',
      command: _list,
    ),
  ];
}

const String _list = 'dartisan route:list';

/// The most paths named for one request, and the most routes listed.
const int _mostPlaces = 3;
const int _mostRoutes = 10;

String _listed(List<RouteEntry> routes, String Function(RouteEntry) line) => [
  for (final route in routes.take(_mostRoutes)) line(route),
  if (routes.length > _mostRoutes) '${routes.length - _mostRoutes} more',
].join(', ');

String _place(RouteEntry route) =>
    '${route.domainPattern?.source ?? ''}${route.path}';

/// `GET|HEAD /users/{user} (users.show)`.
String _label(RouteEntry route) =>
    '${route.methods.join('|')} ${_place(route)}'
    '${route.routeName == null ? '' : ' (${route.routeName})'}';

/// [pattern] without the anchors `RouteEntry.where` puts around it.
String _shown(String pattern) =>
    pattern.startsWith('^(?:') && pattern.endsWith(r')$')
    ? pattern.substring(4, pattern.length - 2)
    : pattern;

/// The routes near [path], the nearest first: of two as near the one that
/// answers [host], then the one that answers [method], then the one
/// registered first.
List<RouteEntry> _nearest(
  Router router,
  String method,
  String path,
  String? host,
) {
  final search = _PathSearch(path);
  final found = <({RouteEntry route, int distance, int order})>[];
  for (final (order, route) in router.routes.indexed) {
    int? least;
    for (final variant in Router.expandOptional(route.path)) {
      final distance = search.distance(RadixTree.splitPath(variant));
      if (distance != null && (least == null || distance < least)) {
        least = distance;
      }
    }
    if (least != null) {
      found.add((route: route, distance: least, order: order));
    }
  }
  final name = host == null ? null : DomainPattern.normalize(host);
  int other(RouteEntry route) {
    final domain = route.domainPattern;
    final elsewhere =
        domain != null && (name == null || domain.match(name) == null);
    return (elsewhere ? 2 : 0) + (route.methods.contains(method) ? 0 : 1);
  }

  found.sort((a, b) {
    final byDistance = a.distance.compareTo(b.distance);
    if (byDistance != 0) {
      return byDistance;
    }
    final byOther = other(a.route).compareTo(other(b.route));
    return byOther != 0 ? byOther : a.order.compareTo(b.order);
  });
  return [for (final one in found) one.route];
}

/// How far a requested path is from the paths of the routes.
///
/// Segment by segment: a path with one segment more or less than any route
/// is refused by its length, a segment too long to be a name by
/// [NearestName], and a name is compared once per place, however many
/// routes share it.
final class _PathSearch {
  _PathSearch(String path) : _path = RadixTree.splitPath(path);

  /// What a segment too few or too many counts, in slips.
  static const int _segment = 2;

  final List<String> _path;
  final Map<int, ({NearestName search, Map<String, int?> slips})> _names = {};

  /// The slips between the path and [route], or null when it is not near:
  /// the same segments, each near or a parameter, or the very same ones but
  /// for one more or less at an end (a forgotten `/api`). A route of
  /// parameters alone is near everything, so it is never named.
  int? distance(List<String> route) {
    final wildcard =
        route.isNotEmpty && RadixTree.wildcardName(route.last) != null;
    if (route.length == _path.length ||
        (wildcard && route.length < _path.length)) {
      return _aligned(route);
    }
    final longer = route.length - _path.length;
    if (longer == 1) {
      return _same(route, 1, 0, _path.length) ||
              _same(route, 0, 0, _path.length)
          ? _segment
          : null;
    }
    if (longer == -1) {
      return _same(route, 0, 1, route.length) ||
              _same(route, 0, 0, route.length)
          ? _segment
          : null;
    }
    return null;
  }

  int? _aligned(List<String> route) {
    var named = false;
    var total = 0;
    for (var i = 0; i < route.length; i++) {
      final segment = route[i];
      if (_isParameter(segment)) {
        continue;
      }
      named = true;
      if (segment == _path[i]) {
        continue;
      }
      final names = _names[i] ??= (search: NearestName(_path[i]), slips: {});
      final slips = names.slips.putIfAbsent(
        segment,
        () => names.search.slips(segment),
      );
      if (slips == null) {
        return null;
      }
      total += slips;
    }
    return named ? total : null;
  }

  /// Whether the [count] segments of [route] from [routeFrom] are those of
  /// the path from [pathFrom].
  bool _same(List<String> route, int routeFrom, int pathFrom, int count) {
    var named = false;
    for (var i = 0; i < count; i++) {
      final segment = route[routeFrom + i];
      if (_isParameter(segment)) {
        continue;
      }
      if (segment != _path[pathFrom + i]) {
        return false;
      }
      named = true;
    }
    return named;
  }

  static bool _isParameter(String segment) =>
      RadixTree.paramName(segment) != null ||
      RadixTree.wildcardName(segment) != null;
}
