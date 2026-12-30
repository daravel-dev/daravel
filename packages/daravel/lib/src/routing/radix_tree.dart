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

final class _Node<T extends Object> {
  final Map<String, _Node<T>> statics = <String, _Node<T>>{};
  final List<_Node<T>> params = <_Node<T>>[];
  List<_Spanning<T>>? spanning;
  _Node<T>? wildcard;
  String? name;
  final List<T> values = <T>[];
}

/// A route whose parameter [name] takes several segments at a node, because
/// its constraint allows a slash, and the segments [after] it.
final class _Spanning<T extends Object> {
  _Spanning(this.value, this.name, this.pattern, this.after, this.earlier);

  final T value;
  final String name;

  /// What the whole text of the parameter must match.
  final RegExp pattern;
  final List<({String? param, String text, String sent})> after;

  /// Those of the parameters before it in the same path, in their order,
  /// each with the number of segments before it.
  final List<(int, _Spanning<T>)> earlier;
}

/// The path of one lookup. What a parameter captures is decoded, and the
/// rest a wildcard captures joined, once per position and not once per
/// route that asks: with many routes, a long path held the isolate for as
/// long as all of them took.
final class _RequestPath {
  _RequestPath(this._path) : segments = RadixTree.splitPath(_path);

  final String _path;

  /// The segments as sent.
  final List<String> segments;

  /// The index of the first segment after an empty one (`b` of `/a//b`), or
  /// -1. No route has an empty segment, so only what takes the rest of a path
  /// takes this one, as in Laravel.
  late final int afterEmpty = _afterEmpty();

  int _afterEmpty() {
    final empty = _path.indexOf('//');
    if (empty < 0) {
      return -1;
    }
    for (var i = empty; i < _path.length; i++) {
      if (_path.codeUnitAt(i) != 0x2F) {
        return RadixTree.splitPath(_path.substring(0, empty)).length;
      }
    }
    return -1; // At the end of the path, which may have a slash or more.
  }

  /// Looked for once, and only when a parameter captures something.
  late final bool _escaped = _path.contains('%');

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
/// A node may hold several values (routes registered for the same path, e.g.
/// `/posts/{id}` constrained to digits and `/posts/{slug}` for the rest) and
/// several parameter children with different names; [lookup] visits them in
/// registration order and returns the first one accepted by the predicate,
/// which gives Laravel's "first matching route wins" semantics with
/// constraints.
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
    var literal = true;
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
        final existing = node.wildcard;
        if (existing != null && existing.name != wildcard) {
          throw ArgumentError(
            'Conflicting wildcard names "${existing.name}" and "$wildcard" '
            'in route "$path".',
          );
        }
        node = node.wildcard ??= (_Node<T>()..name = wildcard);
        literal = false;
        continue;
      }
      final param = paramName(segment);
      if (param != null) {
        // Only the last one, or a route would come before those of another
        // name that were registered between: the children are asked in turn.
        final last = node.params.lastOrNull;
        if (last != null && last.name == param) {
          node = last;
        } else {
          final child = _Node<T>()..name = param;
          node.params.add(child);
          node = child;
        }
        literal = false;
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
    node.values.add(value);
    if (literal) {
      _literals['/${segments.join('/')}'] = node;
      _literals['/${segments.map(spelled).join('/')}'] = node;
    }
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
        final spanning = _Spanning<T>(value, name, pattern, after, [
          ...earlier,
        ]);
        (node.spanning ??= <_Spanning<T>>[]).add(spanning);
        earlier.add((at, spanning));
        _spans = true;
      }
      // The one [insert] has just put [value] under.
      node = node.params.lastWhere((child) => child.name == name);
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
    return node == null ? null : _select(node, <String, String>{}, accept);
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

  /// [lookup] that hands [accept] the working map of the search, not a
  /// copy: for a predicate that neither keeps nor changes the map. Without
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
    return _match(_root, sent, 0, <String, String>{}, accepts) ??
        (spans && _spans
            ? _match(_root, sent, 0, <String, String>{}, accepts, spans: true)
            : null);
  }

  /// The first route under [node] for the segments of [path] from [index] on.
  /// With [spans] one parameter of it takes several of them, else none does.
  RouteMatch<T>? _match(
    _Node<T> node,
    _RequestPath path,
    int index,
    Map<String, String> params,
    MatchPredicate<T> accept, {
    bool spans = false,
  }) {
    if (index == path.segments.length) {
      if (!spans) {
        return _select(node, params, accept);
      }
      return index == 0 ? _matchRoot(params, accept) : null;
    }
    if (index != path.afterEmpty) {
      final staticChild = node.statics[path.segments[index]];
      if (staticChild != null) {
        final found = _match(
          staticChild,
          path,
          index + 1,
          params,
          accept,
          spans: spans,
        );
        if (found != null) {
          return found;
        }
      }

      for (final paramChild in node.params) {
        final name = paramChild.name!;
        final previous = params[name];
        params[name] = path.decoded(index);
        final found = _match(
          paramChild,
          path,
          index + 1,
          params,
          accept,
          spans: spans,
        );
        if (found != null) {
          return found;
        }
        if (previous == null) {
          params.remove(name);
        } else {
          params[name] = previous;
        }
      }
    }
    return spans
        ? _matchSpanning(node, path, index, params, accept)
        : _matchWildcard(node, path, index, params, accept);
  }

  RouteMatch<T>? _matchWildcard(
    _Node<T> node,
    _RequestPath path,
    int index,
    Map<String, String> params,
    MatchPredicate<T> accept,
  ) {
    final wildcard = node.wildcard;
    if (wildcard == null) {
      return null;
    }
    final name = wildcard.name!;
    final previous = params[name];
    params[name] = path.rest(index);
    final found = _select(wildcard, params, accept);
    if (found != null &&
        !(_spans && (yields?.call(found.value, params) ?? false))) {
      return found;
    }
    // A copy: the search goes on with the working map.
    final nothing = found == null
        ? null
        : RouteMatch<T>(found.value, {...params});
    if (previous == null) {
      params.remove(name);
    } else {
      params[name] = previous;
    }
    return nothing == null
        ? null
        : _match(node, path, index, params, accept, spans: true) ?? nothing;
  }

  /// The first route with a parameter at [node] that takes several segments.
  RouteMatch<T>? _matchSpanning(
    _Node<T> node,
    _RequestPath path,
    int index,
    Map<String, String> params,
    MatchPredicate<T> accept,
  ) {
    for (final route in node.spanning ?? <_Spanning<T>>[]) {
      final found = _divide(route, path, index, params, accept);
      if (found == null) {
        continue;
      }
      // The first of its parameters that can takes them, as in Laravel, where
      // each takes as much as it can.
      for (final (at, first) in route.earlier) {
        if (_divide(first, path, at, params, accept) case final before?) {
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
    Map<String, String> params,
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
    final all = <String, String>{...params, route.name: value};
    for (var i = 0; i < after.length; i++) {
      if (after[i].param case final name?) {
        all[name] = path.decoded(end + i);
      }
    }
    return accept(route.value, all) ? RouteMatch<T>(route.value, all) : null;
  }

  /// `/` for `/{any}` whose constraint takes an empty text, without the
  /// parameter, as in Laravel.
  RouteMatch<T>? _matchRoot(
    Map<String, String> params,
    MatchPredicate<T> accept,
  ) {
    for (final route in _root.spanning ?? <_Spanning<T>>[]) {
      if (route.after.isEmpty &&
          route.pattern.hasMatch('') &&
          accept(route.value, params)) {
        return RouteMatch<T>(route.value, params);
      }
    }
    return null;
  }

  RouteMatch<T>? _select(
    _Node<T> node,
    Map<String, String> params,
    MatchPredicate<T> accept,
  ) {
    for (final value in node.values) {
      if (accept(value, params)) {
        // The working map of this lookup, not a copy: once a route is
        // found, the search returns and nothing changes the map again.
        return RouteMatch<T>(value, params);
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
