import 'package:meta/meta.dart' show internal;

/// Result of a successful [RadixTree.lookup].
final class RouteMatch<T extends Object> {
  /// A match of [value] with its path [params].
  const RouteMatch(this.value, this.params);

  /// The matched value.
  final T value;

  /// The path parameters.
  final Map<String, String> params;
}

/// Decides whether [value] accepts the captured [params] (route constraints).
typedef MatchPredicate<T extends Object> = bool Function(
  T value,
  Map<String, String> params,
);

/// A place in a path. It has one child for a parameter, whatever the routes
/// call it: with one per name, the names decided which route answers.
final class _Node<T extends Object> {
  final Map<String, _Node<T>> statics = <String, _Node<T>>{};
  _Node<T>? param;
  List<_Spanning<T>>? spanning;

  /// Those of the routes whose wildcard takes the rest from here on.
  List<_Leaf<T>>? wildcards;
  final List<_Leaf<T>> values = <_Leaf<T>>[];
}

/// The parameters of a path, each with the number of segments before it.
typedef _Names = List<(int, String)>;

/// A registered [value] and what its path calls the parameters. The routes of
/// one place in a row that call them the same have the same list.
final class _Leaf<T extends Object> {
  _Leaf(this.value, this.names);

  final T value;
  final _Names names;
}

/// A route whose parameter [name] takes several segments at a node, because
/// its constraint allows a slash, and the segments [after] it.
final class _Spanning<T extends Object> {
  _Spanning(
    this.value,
    this.before,
    this.name,
    this.pattern,
    this.after,
    this.earlier,
  );

  final T value;

  /// The parameters before it.
  final _Names before;
  final String name;

  /// What the whole text of the parameter must match.
  final RegExp pattern;
  final List<({String? param, String text, String sent})> after;

  /// Those of the parameters before it in the same path, in their order,
  /// each with the number of segments before it.
  final List<(int, _Spanning<T>)> earlier;

  /// Whether this one goes before [other], of the same node and registered
  /// before it, for a path that both have. The segments of the path decide,
  /// the first in which the two differ: the one that takes fewer of them has
  /// a segment of its own where the other still takes them all, and fixed
  /// text goes before a parameter.
  bool goesBefore(_Spanning<T> other) {
    if (after.length != other.after.length) {
      return after.length > other.after.length;
    }
    for (var i = 0; i < after.length; i++) {
      final isText = after[i].param == null;
      if (isText != (other.after[i].param == null)) {
        return isText;
      }
    }
    return false;
  }
}

/// The path of one lookup. What a parameter captures is decoded, and the
/// rest a wildcard captures joined, once per position and not once per
/// route that asks: with many routes, a long path held the isolate for as
/// long as all of them took.
final class _RequestPath {
  /// Divides [_path] as [RadixTree.splitPath] does, and sees on the way what
  /// else is asked of its characters.
  _RequestPath(this._path) {
    final path = _path;
    var start = 0;
    var hasEmpty = false;
    for (var i = 0; i < path.length; i++) {
      final unit = path.codeUnitAt(i);
      if (unit == 0x2F) {
        if (i > start) {
          _add(start, i, hasEmpty);
        } else if (i > 0) {
          hasEmpty = true;
        }
        start = i + 1;
      } else if (unit == 0x25) {
        _escaped = true;
      }
    }
    if (start < path.length) {
      _add(start, path.length, hasEmpty);
    }
  }

  void _add(int start, int end, bool hasEmptyBefore) {
    if (hasEmptyBefore && afterEmpty < 0) {
      afterEmpty = segments.length;
    }
    segments.add(_path.substring(start, end));
  }

  final String _path;

  /// The segments as sent.
  final List<String> segments = <String>[];

  /// The index of the first segment after an empty one (`b` of `/a//b`), or
  /// -1. No route has an empty segment, so only what takes the rest of a path
  /// takes this one, as in Laravel.
  /// The end of the path may have a slash or more, which is no such thing.
  int afterEmpty = -1;

  /// Whether a `%` is in it.
  bool _escaped = false;

  List<String?>? _decoded;
  List<String?>? _rests;

  /// The segment at [index], decoded.
  String decoded(int index) {
    if (!_escaped) {
      return segments[index];
    }
    final all = _decoded ??= List<String?>.filled(segments.length, null);
    return all[index] ??= RadixTree._decode(segments[index]);
  }

  /// What the parameters called [names] take: one segment each, the one at
  /// [wildcard] the rest.
  Map<String, String> captured(_Names names, {int? wildcard}) =>
      <String, String>{
        for (final (index, name) in names)
          name: index == wildcard ? rest(index) : decoded(index),
      };

  /// The segments from [index] on, decoded and joined by `/`.
  String rest(int index) {
    if (index == segments.length - 1) {
      return decoded(index);
    }
    final all = _rests ??= List<String?>.filled(segments.length, null);
    return all[index] ??= between(index, segments.length);
  }

  (int, int, String)? _between;

  /// The segments from [start] to before [end], decoded and joined by `/`.
  /// The last one asked for is kept: the routes at a node ask for the same.
  String between(int start, int end) {
    if (_between case (final from, final to, final text)
        when from == start && to == end) {
      return text;
    }
    final text = [for (var i = start; i < end; i++) decoded(i)].join('/');
    _between = (start, end, text);
    return text;
  }

  /// The segments with the empty ones, but for those at the end of the path,
  /// which has a segment.
  late final List<String> _withEmpty = _divideAll();

  List<String> _divideAll() {
    var end = _path.length;
    while (_path.codeUnitAt(end - 1) == 0x2F) {
      end--;
    }
    return _path.substring(_path.startsWith('/') ? 1 : 0, end).split('/');
  }

  (int, int, String?)? _whole;

  /// The text from the segment at [start], before which no empty one is, to
  /// before the last [after], with the empty segments in it, as Laravel's
  /// expression takes it. Null where one of the last is empty.
  String? whole(int start, int after) {
    if (_whole case (final from, final last, final text)
        when from == start && last == after) {
      return text;
    }
    final end = _withEmpty.length - after;
    final text = _withEmpty.skip(end).any((segment) => segment.isEmpty)
        ? null
        : _withEmpty.getRange(start, end).map(RadixTree._decode).join('/');
    _whole = (start, after, text);
    return text;
  }
}

/// Segment-based route tree with static > parameter > wildcard priority and
/// backtracking (BLUEPRINT_V2 §7.3.1). A parameter takes several segments,
/// if its constraint allows a slash, of a path that no route has otherwise.
///
/// A node may hold several values: routes whose paths differ in nothing but
/// the names of the parameters, e.g. `/posts/{id}` constrained to digits and
/// `/posts/{slug}` for the rest. [lookup] asks them in registration order and
/// returns the first one accepted by the predicate, which gives Laravel's
/// "first matching route wins" semantics with constraints. The names are kept
/// beside the value and have no part in the search.
///
/// Supported syntaxes: `/users/{id}`, `/users/:id`, `/files/{path*}`,
/// `/files/*path`. Wildcards must be the last segment.
final class RadixTree<T extends Object> {
  /// Whether the value of a wildcard has nothing for what it captured (the
  /// files of a directory, for one that is not there). The parameters of its
  /// place and of those below that take several segments are asked then
  /// before the value answers.
  @internal
  MatchPredicate<T>? yields;

  final _Node<T> _root = _Node<T>();

  /// Whether a parameter of any path may take several segments.
  bool _spans = false;

  /// The nodes of the paths without a parameter or a wildcard, by the path
  /// as a client that spells it plainly sends it (`/a/b`). Only [insert]
  /// adds to it, never a lookup: what clients ask for would fill it.
  final Map<String, _Node<T>> _literals = <String, _Node<T>>{};

  static bool _acceptAll<T extends Object>(T value, Map<String, String> p) =>
      true;

  /// Registers [value] for [path].
  void insert(String path, T value) {
    final segments = splitPath(path);
    final names = <(int, String)>[];
    var node = _root;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final wildcard = wildcardName(segment);
      if (wildcard != null) {
        if (i != segments.length - 1) {
          throw ArgumentError(
            'Wildcard segment must be last in route "$path".',
          );
        }
        names.add((i, wildcard));
        _add(node.wildcards ??= <_Leaf<T>>[], value, names);
        return;
      }
      final param = paramName(segment);
      if (param != null) {
        names.add((i, param));
        node = node.param ??= _Node<T>();
        continue;
      }
      // Under the text a client sends too: `é` arrives as `%C3%A9`.
      final sent = spelled(segment);
      final child = node.statics.putIfAbsent(sent, _Node<T>.new);
      if (sent != segment) {
        node.statics[segment] = child;
      }
      node = child;
    }
    _add(node.values, value, names);
    if (names.isEmpty) {
      _literals['/${segments.join('/')}'] = node;
      _literals['/${segments.map(spelled).join('/')}'] = node;
    }
  }

  static void _add<T extends Object>(
    List<_Leaf<T>> leaves,
    T value,
    _Names names,
  ) {
    final last = leaves.lastOrNull?.names;
    leaves.add(_Leaf<T>(value, _isSame(last, names) ? last! : names));
  }

  static bool _isSame(_Names? one, _Names other) {
    if (one == null || one.length != other.length) {
      return false;
    }
    for (var i = 0; i < one.length; i++) {
      if (one[i] != other[i]) {
        return false;
      }
    }
    return true;
  }

  /// Lets the parameters of [path], which [insert] was given with [value],
  /// take several segments too, where their text with the slashes matches
  /// their pattern in [patterns]. One of them takes all that the path has
  /// more, the first whose patterns hold, and what is beside it one segment
  /// each: there is one way per parameter to divide a path, and a long one
  /// costs no search.
  @internal
  void insertSpanning(String path, T value, Map<String, RegExp> patterns) {
    final segments = splitPath(path);
    if (segments.isEmpty || wildcardName(segments.last) != null) {
      return; // A wildcard takes the rest.
    }
    final before = <(int, String)>[];
    final earlier = <(int, _Spanning<T>)>[];
    var node = _root;
    for (final (at, segment) in segments.indexed) {
      final name = paramName(segment);
      if (name == null) {
        node = node.statics[segment]!;
        continue;
      }
      if (patterns[name] case final pattern?) {
        final after = [
          for (final next in segments.skip(at + 1))
            (param: paramName(next), text: next, sent: spelled(next)),
        ];
        final spanning = _Spanning<T>(
          value,
          [...before],
          name,
          pattern,
          after,
          [...earlier],
        );
        final all = node.spanning ??= <_Spanning<T>>[];
        var place = all.length;
        while (place > 0 && spanning.goesBefore(all[place - 1])) {
          place--;
        }
        all.insert(place, spanning);
        earlier.add((at, spanning));
        _spans = true;
      }
      before.add((at, name));
      node = node.param!;
    }
  }

  /// What [lookupTrusted] finds for a [path] that is written as one without
  /// parameters was inserted, or null: it may find something then too. The
  /// search looks at that node before any other, since a static segment
  /// goes before a parameter and a wildcard. [accept] may be asked again
  /// by the search that follows.
  @internal
  RouteMatch<T>? lookupLiteral(String path, MatchPredicate<T> accept) {
    final node = _literals[path];
    if (node == null) {
      return null;
    }
    const params = <String, String>{};
    for (final leaf in node.values) {
      if (accept(leaf.value, params)) {
        return RouteMatch<T>(leaf.value, params);
      }
    }
    return null;
  }

  /// Finds the first route matching [path] whose [accept] predicate passes.
  ///
  /// [accept] gets a copy of the parameters for each candidate, so a
  /// predicate may keep or change the map it is given without touching
  /// the match.
  RouteMatch<T>? lookup(String path, {MatchPredicate<T>? accept}) =>
      lookupTrusted(
        path,
        accept: accept == null
            ? null
            : (value, params) => accept(value, Map<String, String>.of(params)),
      );

  /// [lookup] that hands [accept] the map of the match itself, not a copy:
  /// for a predicate that neither keeps nor changes the map. Without
  /// [spans] it stops before the routes that have [path] only where one
  /// parameter takes several segments of it ([insertSpanning]), but where it
  /// finds a route that [yields] it goes on to those all the same.
  @internal
  RouteMatch<T>? lookupTrusted(
    String path, {
    MatchPredicate<T>? accept,
    bool spans = true,
  }) {
    final sent = _RequestPath(path);
    final accepts = accept ?? _acceptAll;
    return _match(_root, sent, 0, accepts) ??
        (spans && _spans ? _match(_root, sent, 0, accepts, spans: true) : null);
  }

  /// The first route under [node] for the segments of [path] from [index] on.
  /// With [spans] one parameter of it takes several of them, else none does.
  RouteMatch<T>? _match(
    _Node<T> node,
    _RequestPath path,
    int index,
    MatchPredicate<T> accept, {
    bool spans = false,
  }) {
    if (index == path.segments.length) {
      if (!spans) {
        return _select(node.values, path, accept);
      }
      return index == 0 ? _matchRoot(accept) : null;
    }
    if (index != path.afterEmpty) {
      final next = node.statics[path.segments[index]];
      if (next != null) {
        final found = _match(next, path, index + 1, accept, spans: spans);
        if (found != null) {
          return found;
        }
      }
      final param = node.param;
      if (param != null) {
        final found = _match(param, path, index + 1, accept, spans: spans);
        if (found != null) {
          return found;
        }
      }
    }
    return spans
        ? _matchSpanning(node, path, index, accept)
        : _matchWildcard(node, path, index, accept);
  }

  RouteMatch<T>? _matchWildcard(
    _Node<T> node,
    _RequestPath path,
    int index,
    MatchPredicate<T> accept,
  ) {
    final wildcards = node.wildcards;
    if (wildcards == null) {
      return null;
    }
    final found = _select(wildcards, path, accept, wildcard: index);
    if (found == null ||
        !(_spans && (yields?.call(found.value, found.params) ?? false))) {
      return found;
    }
    return _match(node, path, index, accept, spans: true) ?? found;
  }

  /// The first route with a parameter at [node] that takes several segments.
  RouteMatch<T>? _matchSpanning(
    _Node<T> node,
    _RequestPath path,
    int index,
    MatchPredicate<T> accept,
  ) {
    for (final route in node.spanning ?? <_Spanning<T>>[]) {
      final found = _divide(route, path, index, accept);
      if (found == null) {
        continue;
      }
      // The first of its parameters that can takes them, as in Laravel, where
      // each takes as much as it can.
      for (final (at, first) in route.earlier) {
        if (_divide(first, path, at, accept) case final before?) {
          return before;
        }
      }
      return found;
    }
    return null;
  }

  /// [route] with two segments or more in its parameter: one is what the
  /// parameter's own node takes.
  RouteMatch<T>? _divide(
    _Spanning<T> route,
    _RequestPath path,
    int index,
    MatchPredicate<T> accept,
  ) {
    final after = route.after;
    final end = path.segments.length - after.length;
    final hasEmpty = path.afterEmpty >= index;
    if (end - index < (hasEmpty ? 1 : 2)) {
      return null;
    }
    for (var i = 0; i < after.length; i++) {
      final segment = path.segments[end + i];
      final expected = after[i];
      if (expected.param == null &&
          segment != expected.sent &&
          segment != expected.text) {
        return null;
      }
    }
    final value = hasEmpty
        ? path.whole(index, after.length)
        : end == path.segments.length
        ? path.rest(index)
        : path.between(index, end);
    if (value == null || !route.pattern.hasMatch(value)) {
      return null;
    }
    final all = path.captured(route.before)..[route.name] = value;
    for (var i = 0; i < after.length; i++) {
      if (after[i].param case final name?) {
        all[name] = path.decoded(end + i);
      }
    }
    return accept(route.value, all) ? RouteMatch<T>(route.value, all) : null;
  }

  /// `/` for `/{any}` whose constraint takes an empty text, without the
  /// parameter, as in Laravel.
  RouteMatch<T>? _matchRoot(MatchPredicate<T> accept) {
    final params = <String, String>{};
    for (final route in _root.spanning ?? <_Spanning<T>>[]) {
      if (route.after.isEmpty &&
          route.pattern.hasMatch('') &&
          accept(route.value, params)) {
        return RouteMatch<T>(route.value, params);
      }
    }
    return null;
  }

  /// The first of [leaves] that [accept] takes for [path]; the parameter at
  /// [wildcard], if given, takes the rest.
  RouteMatch<T>? _select(
    List<_Leaf<T>> leaves,
    _RequestPath path,
    MatchPredicate<T> accept, {
    int? wildcard,
  }) {
    _Names? names;
    var params = const <String, String>{};
    for (final leaf in leaves) {
      // One map for all that call the parameters the same: nobody changes it.
      if (!identical(leaf.names, names)) {
        names = leaf.names;
        params = path.captured(names, wildcard: wildcard);
      }
      if (accept(leaf.value, params)) {
        return RouteMatch<T>(leaf.value, params);
      }
    }
    return null;
  }

  static String _decode(String segment) {
    if (!segment.contains('%')) {
      return segment; // Nothing escaped: the segment itself.
    }
    try {
      return Uri.decodeComponent(segment);
    } on ArgumentError {
      return segment;
    } on FormatException {
      return segment; // Bytes that are not UTF-8: the segment as sent.
    }
  }

  /// Splits a path into non-empty segments (`/a//b/` → `[a, b]`), in one
  /// pass into one list.
  static List<String> splitPath(String path) {
    final segments = <String>[];
    var start = 0;
    while (start <= path.length) {
      var slash = path.indexOf('/', start);
      if (slash < 0) {
        slash = path.length;
      }
      if (slash > start) {
        segments.add(path.substring(start, slash));
      }
      start = slash + 1;
    }
    return segments;
  }

  /// The static [segment] as a client sends it, with what a path cannot hold
  /// escaped: `a b` is `a%20b`, and `a%20b` stays itself.
  @internal
  static String spelled(String segment) => _plain.hasMatch(segment)
      ? segment
      : Uri(path: '/$segment').path.substring(1);

  static final RegExp _plain = RegExp(r'^[A-Za-z0-9._~-]*$');

  /// Returns the parameter name for `{id}` / `:id` segments, else `null`.
  /// An optional marker (`{id?}`) is stripped; see [isOptional].
  static String? paramName(String segment) {
    if (segment.length > 2 &&
        segment.startsWith('{') &&
        segment.endsWith('}')) {
      var inner = segment.substring(1, segment.length - 1);
      if (inner.endsWith('*')) {
        return null;
      }
      if (inner.endsWith('?')) {
        inner = inner.substring(0, inner.length - 1);
      }
      // `{post:slug}`: the column belongs to the binding, not the name.
      final colon = inner.indexOf(':');
      return colon == -1 ? inner : inner.substring(0, colon);
    }
    if (segment.length > 1 && segment.startsWith(':')) {
      return segment.substring(1);
    }
    return null;
  }

  /// Whether [segment] is an optional parameter (`{slug?}`).
  static bool isOptional(String segment) =>
      segment.length > 3 && segment.startsWith('{') && segment.endsWith('?}');

  /// Returns the wildcard name for `{path*}` / `*path` segments, else `null`.
  static String? wildcardName(String segment) {
    if (segment.length > 3 &&
        segment.startsWith('{') &&
        segment.endsWith('*}')) {
      return segment.substring(1, segment.length - 2);
    }
    if (segment.length > 1 && segment.startsWith('*')) {
      return segment.substring(1);
    }
    return null;
  }
}
