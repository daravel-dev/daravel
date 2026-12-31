import 'host_header.dart';

/// The URI of a request read off a socket. No string a client sent is
/// joined into one but a target [_isPlain] has gone through:
///
/// - the scheme of the listener ([secure]); the scheme an absolute-form
///   target writes is not taken (a client can write `https://` on a plain
///   listener);
/// - the authority of the request line's target when it is in absolute
///   form (RFC 9112 §3.2.2: the `Host` header is then ignored), else of the
///   `Host` header ([hosts]), else [listenerAuthority] (HTTP/1.0). It must
///   be `uri-host [":" port]` ([parseHostAuthority]); anything else, and
///   userinfo in an absolute-form target, throws [FormatException];
/// - the path and query of the target, as written.
///
/// Nearly every request asks for a target that `Uri` keeps as it is: that
/// one is put after its [plainOrigin], which [joinRequestUri] does when the
/// whole is asked for. Any other goes through [requestUriInFull], which
/// gives the same.
Uri requestUri(
  Uri target,
  List<String>? hosts, {
  required bool secure,
  required String listenerAuthority,
}) {
  final origin = plainOrigin(
    target,
    hosts,
    secure: secure,
    listenerAuthority: listenerAuthority,
  );
  return origin == null
      ? requestUriInFull(
          target,
          hosts,
          secure: secure,
          listenerAuthority: listenerAuthority,
        )
      : joinRequestUri(origin, target);
}

/// The scheme, host and port of [requestUri], where its path and query are
/// those of [target], or null: then [requestUriInFull] is needed. A `Host`
/// that is none throws a [FormatException] here too.
///
/// Nearly every request names the host the one before it named: that
/// origin is given again.
Uri? plainOrigin(
  Uri target,
  List<String>? hosts, {
  required bool secure,
  required String listenerAuthority,
}) {
  if (target.hasScheme) {
    return null;
  }
  final host = hosts == null || hosts.isEmpty ? listenerAuthority : hosts.first;
  return _isPlain(target.toString()) ? _origin.of(host, secure: secure) : null;
}

/// The URI of [target] on its [plainOrigin].
Uri joinRequestUri(Uri origin, Uri target) => Uri.parse('$origin$target');

final _Origin _origin = _Origin();

/// The start of a request's URI, kept for the next request with its host.
final class _Origin {
  String? _host;
  bool _secure = false;
  Uri _uri = Uri();

  /// Null for an IPv6 address: parsing changes its case, building does not.
  Uri? of(String host, {required bool secure}) {
    if (host != _host || secure != _secure) {
      if (host.startsWith('[')) {
        return null;
      }
      final authority = parseHostAuthority(host);
      if (authority == null) {
        throw const FormatException('Malformed Host.');
      }
      _uri = Uri.parse(
        Uri(
          scheme: secure ? 'https' : 'http',
          host: authority.host,
          port: authority.port,
        ).toString(),
      );
      _host = host;
      _secure = secure;
    }
    return _uri;
  }
}

/// Whether [target] is a path, with a query or not, that a URI holds
/// character for character: no escape, no fragment, no empty query, no
/// segment that starts with a dot (`..` is taken out of a path).
bool _isPlain(String target) {
  final length = target.length;
  if (length == 0 || target.codeUnitAt(0) != 0x2F) {
    return false;
  }
  // The place after the last `/` of the path: past the end in the query.
  var segment = 1;
  for (var i = 1; i < length; i++) {
    final unit = target.codeUnitAt(i);
    if (unit >= 128) {
      return false;
    }
    if (_plain.codeUnitAt(unit) == 0x31) {
      continue;
    }
    if (unit == 0x3F) {
      segment = length;
    } else if (unit == 0x2F) {
      // `//`.
      if (i == segment) {
        return false;
      }
      if (segment < length) {
        segment = i + 1;
      }
    } else if (unit != 0x2E || i == segment) {
      // `/.`, and what is escaped.
      return false;
    }
  }
  return target.codeUnitAt(length - 1) != 0x3F;
}

/// By code unit, `1` for what RFC 3986 lets stand anywhere in a path and in a
/// query as it is: not `.` and `/`, which do not start a segment.
const String _plain =
    '00000000000000000000000000000000'
    // !   $   & ' ( ) * + , -     0-9 : ;   =     (no space " # % < > ?)
    '0100101111111100'
    '1111111111110100'
    // @ A-Z, no [ \ ] ^, and _
    '1111111111111111'
    '1111111111100001'
    // no `, a-z, no { | }, and ~
    '0111111111111111'
    '1111111111100010';

/// [requestUri], built from its parts.
Uri requestUriInFull(
  Uri target,
  List<String>? hosts, {
  required bool secure,
  required String listenerAuthority,
}) {
  final scheme = secure ? 'https' : 'http';
  final HostAuthority? authority;
  final String raw;
  if (target.hasScheme) {
    if (target.userInfo.isNotEmpty) {
      throw const FormatException('Userinfo in the request target.');
    }
    authority = parseHostAuthority(
      target.hasPort ? target.authority : _bracketed(target.host),
    );
    raw = _pathAndQuery(target);
  } else {
    authority = parseHostAuthority(
      hosts == null || hosts.isEmpty ? listenerAuthority : hosts.first,
    );
    // `//x/y` is a path here, though Uri.parse reads `x` as an authority.
    raw = target.toString();
  }
  if (authority == null) {
    throw const FormatException('Malformed Host.');
  }
  final hash = raw.indexOf('#');
  final end = hash < 0 ? raw.length : hash;
  final found = raw.indexOf('?');
  final mark = found < 0 || found > end ? -1 : found;
  final query = mark < 0 ? null : raw.substring(mark + 1, end);
  final uri = Uri(
    scheme: scheme,
    host: authority.host,
    port: authority.port,
    path: raw.substring(0, mark < 0 ? end : mark),
    query: query == null || query.isEmpty ? null : query,
  );
  // `Uri` built from parts drops an empty query; the request line kept it
  // (`/p?`). Appended to a URI already built, it changes nothing else.
  return query != null && query.isEmpty ? Uri.parse('$uri?') : uri;
}

/// [host] as an authority writes it: an IPv6 address in brackets.
String _bracketed(String host) => host.contains(':') ? '[$host]' : host;

/// The path and query of an absolute-form [target], as written.
String _pathAndQuery(Uri target) =>
    '${target.path.isEmpty ? '/' : target.path}'
    '${target.hasQuery ? '?${target.query}' : ''}';
