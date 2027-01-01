import '../http/request.dart';
import '../foundation/slashes.dart';
import '../http/response.dart';
import 'data_path.dart';
import 'php_query.dart';

/// `Illuminate\Support\Uri`: an immutable URI to read and change one part at
/// a time, which `dart:core`'s `Uri.replace` makes awkward for queries.
///
/// ```dart
/// DaravelUri.of(request.url).withQuery({'page': 2}).withoutQuery('sort');
/// ```
///
/// Queries read and write like PHP's: `a[b]=1` is a map, and values are
/// escaped as `http_build_query` with RFC 3986 does, brackets included.
final class DaravelUri {
  DaravelUri._(this.raw);

  /// A URI from a [Uri] or a string.
  factory DaravelUri.of(Object uri) =>
      DaravelUri._(uri is Uri ? uri : Uri.parse('$uri'));

  /// The `dart:core` value.
  final Uri raw;

  /// The scheme, or null.
  String? get scheme => raw.scheme.isEmpty ? null : raw.scheme;

  /// The host, or null.
  String? get host => raw.host.isEmpty ? null : raw.host;

  /// The port when given explicitly, or null.
  int? get port => raw.hasPort ? raw.port : null;

  /// The fragment, or null.
  String? get fragment => raw.hasFragment ? raw.fragment : null;

  /// The user name of the user info, or null.
  String? get user =>
      raw.userInfo.isEmpty ? null : raw.userInfo.split(':').first;

  /// The path without its outer slashes; `/` for the root.
  String get path {
    final trimmed = trimSlashes(raw.path);
    return trimmed.isEmpty ? '/' : trimmed;
  }

  /// The path segments, empty ones removed.
  List<String> get pathSegments =>
      path == '/' ? const <String>[] : path.split('/');

  /// The query as PHP reads it.
  Map<String, Object?> get query => parseQueryString(raw.query);

  /// Whether the URI is empty.
  bool get isEmpty => '$raw'.trim().isEmpty;

  /// Whether the URI is not empty.
  bool get isNotEmpty => !isEmpty;

  DaravelUri _rebuild({
    String? scheme,
    String? host,
    Object? port = _keep,
    String? rawPath,
    Object? rawQuery = _keep,
    Object? fragment = _keep,
  }) {
    final keptQuery = raw.hasQuery ? raw.query : null;
    return DaravelUri._(
      Uri(
        scheme: scheme ?? this.scheme,
        userInfo: raw.userInfo.isEmpty ? null : raw.userInfo,
        host: host ?? this.host,
        port: identical(port, _keep) ? this.port : port as int?,
        path: rawPath ?? raw.path,
        query: identical(rawQuery, _keep) ? keptQuery : rawQuery as String?,
        fragment: identical(fragment, _keep)
            ? this.fragment
            : fragment as String?,
      ),
    );
  }

  /// A copy with [scheme].
  DaravelUri withScheme(String scheme) => _rebuild(scheme: scheme);

  /// A copy with [host].
  DaravelUri withHost(String host) => _rebuild(host: host);

  /// A copy with [port], or without one when null.
  DaravelUri withPort(int? port) => _rebuild(port: port);

  /// A copy with [path].
  DaravelUri withPath(String path) =>
      _rebuild(rawPath: path.startsWith('/') ? path : '/$path');

  /// A copy with [fragment].
  DaravelUri withFragment(String fragment) => _rebuild(fragment: fragment);

  /// A copy without a fragment.
  DaravelUri withoutFragment() => _rebuild(fragment: null);

  /// Sets [values] on the query; dots reach into it, as `Arr::set`. With
  /// [merge] off, they are the whole query.
  DaravelUri withQuery(Map<String, Object?> values, {bool merge = true}) {
    final result = merge ? _deepCopy(query) : <String, Object?>{};
    for (final MapEntry(:key, :value) in values.entries) {
      _set(result, key.split('.'), value);
    }
    final encoded = encodePhpQuery(result);
    return _rebuild(rawQuery: encoded.isEmpty ? null : encoded);
  }

  /// Only the [values] whose keys the query does not have; dots reach into it,
  /// as in [withQuery].
  DaravelUri withQueryIfMissing(Map<String, Object?> values) {
    final current = query;
    return withQuery({
      for (final MapEntry(:key, :value) in values.entries)
        if (!current.containsKey(key) &&
            identical(readDataPath(current, key.split('.'), _keep), _keep))
          key: value,
    });
  }

  /// Adds [value], or a list of them, to the list at [key], into which dots
  /// reach as in [withQuery]. A value already in the list stays once. The
  /// keys of a map are kept (`{'k': 'v'}` onto `a` is `a[k]=v`).
  DaravelUri pushOntoQuery(String key, Object? value) {
    final current = readDataPath(query, key.split('.'));
    final added = value is List || value is Map ? value! : [?value];
    if (current is List<Object?>) {
      // Compared as the query holds them, in which 1 is '1'.
      final seen = <String>{};
      return withQuery({
        key: [
          for (final item in [...current, ..._entries(added).values])
            if (seen.add('$item')) item,
        ],
      });
    }
    // PHP's `[...$current, ...$added]`, which numbers what has no name anew.
    final all = <String, Object?>{};
    var next = 0;
    for (final part in [
      current is Map ? current : [?current],
      added,
    ]) {
      for (final MapEntry(key: name, :value) in _entries(part).entries) {
        all[int.tryParse('$name') == null ? '$name' : '${next++}'] = value;
      }
    }
    return withQuery({key: all});
  }

  static Map<Object?, Object?> _entries(Object listOrMap) =>
      listOrMap is List<Object?>
      ? listOrMap.asMap()
      : listOrMap as Map<Object?, Object?>;

  /// Removes a key, or a list of them; `filter.status` names what is below
  /// `filter`, as in [withQuery].
  DaravelUri withoutQuery(Object keys) {
    final left = _deepCopy(query);
    for (final key in keys is List ? keys.cast<String>() : [keys as String]) {
      _remove(left, key);
    }
    return replaceQuery(left);
  }

  /// A copy whose query is exactly [values].
  DaravelUri replaceQuery(Map<String, Object?> values) =>
      withQuery(values, merge: false);

  /// `redirect()->to()` for this URI.
  Response redirect({int status = 302}) =>
      Response.redirect('$this', status: status);

  /// This URI with its query readable.
  String decode() {
    final text = '$this';
    final start = text.indexOf('?');
    if (start == -1) {
      return text;
    }
    // Only the query: the path may hold the same text.
    return text.replaceRange(
      start + 1,
      start + 1 + raw.query.length,
      Uri.decodeComponent(raw.query),
    );
  }

  /// The URI, for JSON.
  String toJson() => '$this';

  @override
  String toString() => '$raw';

  @override
  bool operator ==(Object other) => other is DaravelUri && other.raw == raw;

  @override
  int get hashCode => raw.hashCode;
}

const Object _keep = Object();

Map<String, Object?> _deepCopy(Map<String, Object?> source) => {
  for (final MapEntry(:key, :value) in source.entries)
    key: value is Map<String, Object?> ? _deepCopy(value) : value,
};

/// Removes what [key] names from [target]; whether it was there.
bool _remove(Map<String, Object?> target, String key) {
  final dot = key.indexOf('.');
  if (dot == -1 || target.containsKey(key)) {
    final isThere = target.containsKey(key);
    target.remove(key);
    return isThere;
  }
  final name = key.substring(0, dot);
  final below = switch (target[name]) {
    final Map<String, Object?> map => map,
    // By its indexes, which the rest of a list keeps in PHP.
    final List<Object?> list => {
      for (final (i, item) in list.indexed) '$i': item,
    },
    _ => null,
  };
  final isRemoved = below != null && _remove(below, key.substring(dot + 1));
  if (isRemoved) {
    target[name] = below;
  }
  return isRemoved;
}

void _set(Map<String, Object?> target, List<String> path, Object? value) {
  if (path.length == 1) {
    target[path.first] = value;
    return;
  }
  final next = target[path.first];
  final child = next is Map<String, Object?> ? next : <String, Object?>{};
  target[path.first] = child;
  _set(child, path.sublist(1), value);
}
