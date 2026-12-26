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
  _Node<T>? wildcard;
  String? name;
  final List<T> values = <T>[];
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
    return all[index] ??= [
      for (var i = index; i < segments.length; i++) decoded(i),
    ].join('/');
  }
}

/// Segment-based route tree with static > parameter > wildcard priority and
/// backtracking (BLUEPRINT_V2 §7.3.1).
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
  final _Node<T> _root = _Node<T>();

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
        _Node<T>? child;
        for (final candidate in node.params) {
          if (candidate.name == param) {
            child = candidate;
            break;
          }
        }
        if (child == null) {
          child = _Node<T>()..name = param;
          node.params.add(child);
        }
        node = child;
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
  /// copy: for a predicate that neither keeps nor changes the map.
  @internal
  RouteMatch<T>? lookupTrusted(String path, {MatchPredicate<T>? accept}) =>
      _match(
        _root,
        _RequestPath(path),
        0,
        <String, String>{},
        accept ?? _acceptAll,
      );

  RouteMatch<T>? _match(
    _Node<T> node,
    _RequestPath path,
    int index,
    Map<String, String> params,
    MatchPredicate<T> accept,
  ) {
    if (index == path.segments.length) {
      return _select(node, params, accept);
    }
    final segment = path.segments[index];

    final staticChild = node.statics[segment];
    if (staticChild != null) {
      final found = _match(staticChild, path, index + 1, params, accept);
      if (found != null) {
        return found;
      }
    }

    if (segment.isNotEmpty) {
      for (final paramChild in node.params) {
        final name = paramChild.name!;
        final previous = params[name];
        params[name] = path.decoded(index);
        final found = _match(paramChild, path, index + 1, params, accept);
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

    final wildcardChild = node.wildcard;
    if (wildcardChild != null) {
      final name = wildcardChild.name!;
      params[name] = path.rest(index);
      final found = _select(wildcardChild, params, accept);
      if (found != null) {
        return found;
      }
      params.remove(name);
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
